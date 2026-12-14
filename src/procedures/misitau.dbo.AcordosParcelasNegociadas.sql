/****** Object:  StoredProcedure [dbo].[ProcAcordosParcelasNegociadas]    Script Date: 14/12/2026 11:56:35 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [dbo].[ProcAcordosParcelasNegociadas] as 

------------------------------> Descrição da procedure

/*
	Padrão de escrita: PascalCase
	Nome: ProcAcordosParcelasNegociadas
	DataCriação: 27/07/2026
	Criado por: Leonardo Matheus Talarico
	DataAtualização:
	Atualizado por: Leonardo Matheus Talarico

	Descrição atualização: (Data, Atualizado por, Descrição, git)

	30/07/2026 Leonardo Matheus Talarico: Foi alterado a forma que captura os dados, baseando-se agora na data de penúltima execução da dbo.Acordos para seguir a mesma regra
	consultando diretamente na origem, agora a procedure é mais escalavel.
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.AcordosParcelasNegociadas',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @Agora datetime2(3) = log.FnDataHoraAtual(),
        @UltimoId bigint = 0,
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
Exec misitau.[log].ProcControles
    @TipoLog = 'Execucao',
    @NomeProcedure = @NomeProcedure,
    @StatusExecucao = 'Executando',
    @IdExecucao = @IdExecucao Output;

Begin Try

------------------------------> Leitura do controle de carga

Set @Etapa = 'Leitura do controle de carga';

Select
    @UltimoId = Isnull(UltimoId, 0),
    @UltimaData = Coalesce(Dateadd(minute, -MargemMinutos, UltimaDataAtualizacao), DataInicioCarga),
    @DataInicioCarga = DataInicioCarga,
    @DiasReprocessamento = DiasReprocessamento
From etl.ControleCarga
Where
    NomeTabela = @NomeTabela;

If @@Rowcount = 0
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

/* Destino vazio (primeira carga, truncate manual ou expurgo) => recomeça do zero */
If Not exists (Select 1 From dbo.AcordosParcelasNegociadas)
Begin
    Set @UltimoId = 0;
    Set @UltimaData = @DataInicioCarga;
End;

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

If Object_id('Tempdb..#AcordosParcelasNegociadas') Is not null Drop table #AcordosParcelasNegociadas;
Create table #AcordosParcelasNegociadas (
	IdAcordoParcelaNegociada int,
	IdAcordo int,
	IdTitulo int,
	IdParcela int,
	ValorHonorariosAtualizado money,
	ValorHonorariosCampanha money,
	ValorHonorariosCobrado money
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

/* Cópia do dia: só os acordos que estão em dbo.Acordos (carregada antes, na mesma execução).
   Relê todas as linhas desses acordos a cada ciclo; o upsert só grava o que mudou. */
Drop table if exists #IdsAcordos;
Create table #IdsAcordos (IdAcordo int not null);

Insert into #IdsAcordos With(Tablock) (IdAcordo)
Select 
    a.IdAcordo
From dbo.Acordos a;

Create unique clustered index CxIdsAcordos on #IdsAcordos (IdAcordo);

Insert into #AcordosParcelasNegociadas (
										IdAcordoParcelaNegociada,
										IdAcordo,
										IdTitulo,
										IdParcela,
										ValorHonorariosAtualizado,
										ValorHonorariosCampanha,
										ValorHonorariosCobrado
										)
Select
	IdAcordoParcelaNegociada,
	IdAcordo,
	IdTitulo,
	IdParcela,
	ValorHonorariosAtualizado,
	ValorHonorariosCampanha,
	ValorHonorariosCobrado
From misitau.cob.AcordosParcelasNegociadas a
Where
	Exists (Select 1
			From #IdsAcordos b
			Where
				a.IdAcordo = b.IdAcordo);

Set @LinhasOrigem += @@Rowcount;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgAcordosParcelasNegociadas on #AcordosParcelasNegociadas (IdAcordoParcelaNegociada);

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Select 
    @NovoUltimoId = Max(IdAcordoParcelaNegociada) 
From #AcordosParcelasNegociadas;

If @IdOrfaoMin is not null and @IdOrfaoMin - 1 < Isnull(@NovoUltimoId, @IdOrfaoMin)
    Set @NovoUltimoId = @IdOrfaoMin - 1;

Set @NovaUltimaData = null;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Cria index não clusterizado */
Create nonclustered index IxAcordosParcelasNegociadas on #AcordosParcelasNegociadas (IdAcordo);

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.IdAcordo = s.IdAcordo,
    d.IdTitulo = s.IdTitulo,
    d.IdParcela = s.IdParcela,
    d.ValorHonorariosAtualizado = s.ValorHonorariosAtualizado,
    d.ValorHonorariosCampanha = s.ValorHonorariosCampanha,
    d.ValorHonorariosCobrado = s.ValorHonorariosCobrado
From dbo.AcordosParcelasNegociadas d
Inner join #AcordosParcelasNegociadas s on s.IdAcordoParcelaNegociada = d.IdAcordoParcelaNegociada
Where
    Exists (Select s.IdAcordo, s.IdTitulo, s.IdParcela, s.ValorHonorariosAtualizado, s.ValorHonorariosCampanha, s.ValorHonorariosCobrado
            Except
            Select d.IdAcordo, d.IdTitulo, d.IdParcela, d.ValorHonorariosAtualizado, d.ValorHonorariosCampanha, d.ValorHonorariosCobrado);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into dbo.AcordosParcelasNegociadas (
                                            IdAcordoParcelaNegociada,
                                            IdAcordo,
                                            IdTitulo,
                                            IdParcela,
                                            ValorHonorariosAtualizado,
                                            ValorHonorariosCampanha,
                                            ValorHonorariosCobrado
                                        )
Select
    s.IdAcordoParcelaNegociada,
    s.IdAcordo,
    s.IdTitulo,
    s.IdParcela,
    s.ValorHonorariosAtualizado,
    s.ValorHonorariosCampanha,
    s.ValorHonorariosCobrado
From #AcordosParcelasNegociadas s
Where
    Not exists (Select 1 
                From dbo.AcordosParcelasNegociadas d 
                Where 
                    d.IdAcordoParcelaNegociada = s.IdAcordoParcelaNegociada);

Set @LinhasInseridas = @@Rowcount;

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
    @NomeTabelaOrigem = 'cob.AcordosParcelasNegociadas',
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