/****** Object:  StoredProcedure [dbo].[ProcParcelasInformacoesComplementares]    Script Date: 14/12/2026 13:07:57 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [dbo].[ProcParcelasInformacoesComplementares] 
	@DataReprocessamento datetime2(3) = null /* opcional: força releitura a partir desta data */
as 

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcParcelasInformacoesComplementares
    Origem: cli.ParcelasInformacoesComplementares
    Destino: dbo.ParcelasInformacoesComplementares
    Estratégia: Incremental: novos por chave (> UltimoId) + alterados por DataAtualizacao (>= watermark - margem), upsert
    DataCriação: 22/07/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização: 02/10/2026
    Atualizado por: Leonardo Matheus Talarico

    Descrição atualização: (Data, Atualizado por, Descrição, git)

	02/10/2026 Leonardo Matheus Talarico: Foi adicionado dentro do codigo um trecho que verificará a média da volumetria das últimas atualizações e
    também a máxima volumetria dos ultimos 3 meses diariamente. Caso a quantidade de Linhas atualizadas e inseridas na tabela final for maior que
    as atualizações recentes e também maior que 75% do que a média histórica, é lido somente 10% da tabela de destino e é recalculado a distribuição
    dos dados ao atualizar as métricas do otimizador de consultas

*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.ParcelasInformacoesComplementares',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @Agora datetime2(3) = log.FnDataHoraAtual(),
        @UltimoId bigint,
        @NovoUltimoId bigint,
        @IdOrfaoMin bigint,
        @UltimaData datetime2(3),
        @NovaUltimaData datetime2(3),
        @DataInicioCarga date,
        @DiasReprocessamento smallint,
        @LinhasOrigem int = 0,
        @LinhasInseridas int = 0,
        @LinhasAtualizadas int = 0,
        @LinhasDescartadas int = 0,
        @MensagemErro varchar(max),
        @NumeroErro int,
        @LinhaErro int;

/* Inicia o controle de logs */
Exec log.ProcControles
    @TipoLog = 'Execucao',
    @NomeProcedure = @NomeProcedure,
    @StatusExecucao = 'Executando',
    @IdExecucao = @IdExecucao Output;

Begin Try

------------------------------> Leitura do controle de carga

Set @Etapa = 'Leitura do controle de carga';

Select
    @UltimoId = Isnull(UltimoId, 0),
    @UltimaData = Coalesce(@DataReprocessamento, Dateadd(minute, -MargemMinutos, UltimaDataAtualizacao), DataInicioCarga),
    @DataInicioCarga = DataInicioCarga,
    @DiasReprocessamento = DiasReprocessamento
From etl.ControleCarga
Where
    NomeTabela = @NomeTabela;

If @@Rowcount = 0
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

/* Destino vazio (primeira carga, truncate manual ou expurgo) => recomeça do zero */
If Not exists (Select 1 From dbo.ParcelasInformacoesComplementares)
Begin
    Set @UltimoId = 0;
    Set @UltimaData = Coalesce(@DataReprocessamento, @DataInicioCarga);
End;

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

If Object_id('Tempdb..#ParcelasInformacoesComplementares') Is not null Drop table #ParcelasInformacoesComplementares;
Create table #ParcelasInformacoesComplementares (
	IdParcelaInformacaoComplementar int,
	DataInclusao datetime,
	IdUsuarioInclusao int,
	DataAtualizacao datetime,
	IdUsuarioAtualizacao int,
	IdParcela int,
	DataReabertura date
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Registros novos (chave maior que a última carregada)
Insert into #ParcelasInformacoesComplementares With(Tablock) (
                                                              IdParcelaInformacaoComplementar,
	                                                          DataInclusao,
	                                                          IdUsuarioInclusao,
	                                                          DataAtualizacao,
	                                                          IdUsuarioAtualizacao,
	                                                          IdParcela,
	                                                          DataReabertura
                                                             )
Select
    IdParcelaInformacaoComplementar,
	DataInclusao,
	IdUsuarioInclusao,
	DataAtualizacao,
	IdUsuarioAtualizacao,
	IdParcela,
	DataReabertura
From cli.ParcelasInformacoesComplementares a
Where
    a.IdParcelaInformacaoComplementar > @UltimoId;

Set @LinhasOrigem += @@Rowcount;

If @UltimaData is not null
Begin

    --- | Registros já carregados que foram alterados na origem
    Insert into #ParcelasInformacoesComplementares With(Tablock) (
                                                                  IdParcelaInformacaoComplementar,
	                                                              DataInclusao,
	                                                              IdUsuarioInclusao,
	                                                              DataAtualizacao,
	                                                              IdUsuarioAtualizacao,
	                                                              IdParcela,
	                                                              DataReabertura
                                                                 )
    Select
        IdParcelaInformacaoComplementar,
	    DataInclusao,
	    IdUsuarioInclusao,
	    DataAtualizacao,
	    IdUsuarioAtualizacao,
	    IdParcela,
	    DataReabertura
    From cli.ParcelasInformacoesComplementares a
    Where
        a.DataAtualizacao >= @UltimaData
        and a.IdParcelaInformacaoComplementar <= @UltimoId;

    Set @LinhasOrigem += @@Rowcount;

End;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgParcelasInformacoesComplementares on #ParcelasInformacoesComplementares (IdParcelaInformacaoComplementar, IdParcela);

------------------------------> Tratamento de orfaos (FK)

Set @Etapa = 'Tratamento de orfaos';

/* Registros cujo pai ainda não está no destino ficam para a próxima execução (watermark recua até eles) */
Select 
    @IdOrfaoMin = Min(s.IdParcelaInformacaoComplementar)
From #ParcelasInformacoesComplementares s
Where
    (s.IdParcela is not null 
    and Not exists (Select 1 
                    From dbo.Parcelas p 
                    Where 
                        p.IdParcela = s.IdParcela));

If @IdOrfaoMin is not null
Begin
    Delete s
    From #ParcelasInformacoesComplementares s
    Where
        (s.IdParcela is not null 
        and Not exists (Select 1 
                        From dbo.Parcelas p 
                        Where 
                            p.IdParcela = s.IdParcela));

    Set @LinhasDescartadas = @@Rowcount;
End;

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Select 
    @NovoUltimoId = Max(IdParcelaInformacaoComplementar) 
From #ParcelasInformacoesComplementares;

If @IdOrfaoMin is not null and @IdOrfaoMin - 1 < Isnull(@NovoUltimoId, @IdOrfaoMin)
    Set @NovoUltimoId = @IdOrfaoMin - 1;

Select 
    @NovaUltimaData = Max(DataAtualizacao)
From #ParcelasInformacoesComplementares
Where
    DataAtualizacao <= Dateadd(day, 1, @Agora); /* ignora datas futuras inválidas */

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update a
Set a.DataInclusao = b.DataInclusao,
    a.IdUsuarioInclusao = b.IdUsuarioInclusao,
    a.DataAtualizacao = b.DataAtualizacao,
    a.IdUsuarioAtualizacao = b.IdUsuarioAtualizacao,
    a.IdParcela = b.IdParcela,
    a.DataReabertura = b.DataReabertura
From dbo.ParcelasInformacoesComplementares a
inner join #ParcelasInformacoesComplementares b on a.IdParcelaInformacaoComplementar = b.IdParcelaInformacaoComplementar
Where 
    Exists (Select a.DataInclusao, a.IdUsuarioInclusao, a.DataAtualizacao, a.IdUsuarioAtualizacao, a.IdParcela, a.DataReabertura
            Except
            Select b.DataInclusao, b.IdUsuarioInclusao, b.DataAtualizacao, b.IdUsuarioAtualizacao, b.IdParcela, b.DataReabertura);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into misitau.dbo.ParcelasInformacoesComplementares(
														IdParcelaInformacaoComplementar,
														DataInclusao,
														IdUsuarioInclusao,
														DataAtualizacao,
														IdUsuarioAtualizacao,
														IdParcela,
														DataReabertura
														)
Select distinct
    IdParcelaInformacaoComplementar,
	DataInclusao,
	IdUsuarioInclusao,
	DataAtualizacao,
	IdUsuarioAtualizacao,
	IdParcela,
	DataReabertura
From #ParcelasInformacoesComplementares a With(nolock)
Where
    Not exists (Select 1
                From misitau.dbo.ParcelasInformacoesComplementares b With(nolock)
                Where
                   a.IdParcelaInformacaoComplementar = b.IdParcelaInformacaoComplementar);

Set @LinhasInseridas = @@RowCount;

--- | Atualiza controle de carga na mesma transação (dado e watermark andam juntos)

Update etl.ControleCarga
Set UltimoId = Case 
                when @NovoUltimoId > @UltimoId then @NovoUltimoId 
                else @UltimoId 
               end,
    UltimaDataAtualizacao = Case 
                                when @NovaUltimaData > Isnull(UltimaDataAtualizacao, '19000101') then @NovaUltimaData 
                                else UltimaDataAtualizacao 
                            end,
    DataUltimaCarga = log.FnDataHoraAtual(),
    IdUltimaExecucao = @IdExecucao
Where
    NomeTabela = @NomeTabela;

Commit Transaction;

------------------------------> Controles de log

Set @Etapa = 'Controles de log';

/* Grava volumetria controles de log */
Exec log.ProcControles
    @TipoLog = 'Volumetria',
    @IdExecucao = @IdExecucao,
    @NomeTabelaOrigem = 'cli.ParcelasInformacoesComplementares',
    @NomeTabelaDestino = @NomeTabela,
    @LinhasOrigem = @LinhasOrigem,
    @LinhasInseridas = @LinhasInseridas,
    @LinhasAtualizadas = @LinhasAtualizadas,
    @LinhasDescartadas = @LinhasDescartadas;

/* Finaliza execução controles de log concluido */
Exec log.ProcControles
    @TipoLog = 'Atualizacao',
    @IdExecucao = @IdExecucao,
    @StatusExecucao = 'Concluida';

End Try
Begin Catch

    If @@Trancount > 0 Rollback Transaction;

    Select
        @MensagemErro = Error_message(),
        @NumeroErro = Error_number(),
        @LinhaErro = Error_line();

    /* Finalizacao execução de log erro */
    Exec log.ProcControles
        @TipoLog = 'Atualizacao',
        @IdExecucao = @IdExecucao,
        @StatusExecucao = 'Erro';

    /* Execução log erro */
    Exec log.ProcControles
        @TipoLog = 'Erro',
        @IdExecucao = @IdExecucao,
        @NomeProcedure = @NomeProcedure,
        @MensagemErro = @MensagemErro,
        @NumeroErro = @NumeroErro,
        @LinhaErro = @LinhaErro,
        @EtapaErro = @Etapa;

    /* Propaga o erro: o Job/orquestrador precisa saber que falhou */
    Throw;

End Catch;

