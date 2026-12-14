/****** Object:  StoredProcedure [dbo].[ProcDevedoresInformacoesComplementares]    Script Date: 14/12/2026 15:01:58 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [dbo].[ProcDevedoresInformacoesComplementares] 
	@DataReprocessamento datetime2(3) = null
as 

------------------------------> Descrição da procedure

/*
	Padrão de escrita: PascalCase
    Nome: ProcDevedoresInformacoesComplementares
    Origem: cli.DevedoresInformacoesComplementares
    Destino: dbo.DevedoresInformacoesComplementares
    Estratégia: Incremental: novos por chave (> UltimoId) + alterados por DataAtualizacao (>= watermark - margem), upsert
	DataCriação: 23/07/2026
	Criado por: João Henrique Cavalheiro Grillo
	DataAtualização: 31/07/2028
	Atualizado por: Leonardo Matheus Talarico

	Descrição atualização: (Data, Atualizado por, Descrição, git)

	31/07/2026 Leonardo Matheus Talarico: Refatoramento para melhoria de performance, foi criado um novo index na tabela de origem para melhorar o Not Exists, e adicionado
	uma temporaria antes com carregamento apenas dos dados novos ou atualizado para depois realizar o filtro comparativo com o destino.

	02/10/2026 Leonardo Matheus Talarico: Foi adicionado dentro do codigo um trecho que verificará a média da volumetria das últimas atualizações e
    também a máxima volumetria dos ultimos 3 meses diariamente. Caso a quantidade de Linhas atualizadas e inseridas na tabela final for maior que
    as atualizações recentes e também maior que 75% do que a média histórica, é lido somente 10% da tabela de destino e é recalculado a distribuição
    dos dados ao atualizar as métricas do otimizador de consultas

*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.DevedoresInformacoesComplementares',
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
If Not exists (Select 1 From dbo.DevedoresInformacoesComplementares)
Begin
    Set @UltimoId = 0;
    Set @UltimaData = Coalesce(@DataReprocessamento, @DataInicioCarga);
End;

------------------------------> Criacao das tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

--- | Devedores informações complementares

If Object_id('Tempdb..#DevedoresInformacoesComplementares') Is not null Drop table #DevedoresInformacoesComplementares;
Create table #DevedoresInformacoesComplementares (
	IdDevedorInformacaoComplementar int,
	DataInclusao datetime,
	IdUsuarioInclusao int,
	DataAtualizacao datetime,
	IdUsuarioAtualizacao int,
	IdDevedor int,
	DataNascimento smalldatetime,
	SexoCliente char(1)
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Registros novos (chave maior que a última carregada)
Insert into #DevedoresInformacoesComplementares With(Tablock) (
															   IdDevedorInformacaoComplementar,
															   DataInclusao,
															   IdUsuarioInclusao,
															   DataAtualizacao,
															   IdUsuarioAtualizacao,
															   IdDevedor,
															   DataNascimento,
															   SexoCliente
															  )
Select
    IdDevedorInformacaoComplementar,
	DataInclusao,
	IdUsuarioInclusao,
	DataAtualizacao,
	IdUsuarioAtualizacao,
	IdDevedor,
	DataNascimento,
	SexoCliente
From cli.DevedoresInformacoesComplementares a
Where
    a.IdDevedorInformacaoComplementar > @UltimoId;

Set @LinhasOrigem += @@Rowcount;

If @UltimaData is not null
Begin

    --- | Registros já carregados que foram alterados na origem
    Insert into #DevedoresInformacoesComplementares With(Tablock) (
																  IdDevedorInformacaoComplementar,
																  DataInclusao,
																  IdUsuarioInclusao,
																  DataAtualizacao,
																  IdUsuarioAtualizacao,
																  IdDevedor,
																  DataNascimento,
																  SexoCliente
																 )
    Select
        IdDevedorInformacaoComplementar,
		DataInclusao,
		IdUsuarioInclusao,
		DataAtualizacao,
		IdUsuarioAtualizacao,
		IdDevedor,
		DataNascimento,
		SexoCliente
    From cli.DevedoresInformacoesComplementares a
    Where
        a.DataAtualizacao >= @UltimaData
        and a.IdDevedorInformacaoComplementar <= @UltimoId;

    Set @LinhasOrigem += @@Rowcount;

End;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgDevedoresInformacoesComplementares on #DevedoresInformacoesComplementares (IdDevedorInformacaoComplementar);

/* Registros cujo pai ainda não está no destino ficam para a próxima execução (watermark recua até eles) */
Select 
    @IdOrfaoMin = Min(s.IdDevedorInformacaoComplementar)
From #DevedoresInformacoesComplementares s
Where
    (s.IdDevedor is not null 
    and Not exists (Select 1 
                    From dbo.Devedores p 
                    Where 
                        p.IdDevedor = s.IdDevedor));

If @IdOrfaoMin is not null
Begin
    Delete s
    From #DevedoresInformacoesComplementares s
    Where
        (s.IdDevedor is not null 
        and Not exists (Select 1 
                        From dbo.Devedores p 
                        Where 
                            p.IdDevedor = s.IdDevedor));

    Set @LinhasDescartadas = @@Rowcount;
End;

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Select 
    @NovoUltimoId = Max(IdDevedorInformacaoComplementar) 
From #DevedoresInformacoesComplementares;

If @IdOrfaoMin is not null and @IdOrfaoMin - 1 < Isnull(@NovoUltimoId, @IdOrfaoMin)
    Set @NovoUltimoId = @IdOrfaoMin - 1;

Select 
    @NovaUltimaData = Max(DataAtualizacao)
From #DevedoresInformacoesComplementares
Where
    DataAtualizacao <= Dateadd(day, 1, @Agora); /* ignora datas futuras inválidas */

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.DataInclusao = s.DataInclusao,
	d.IdUsuarioInclusao = s.IdUsuarioInclusao,
	d.DataAtualizacao = s.DataAtualizacao,
	d.IdUsuarioAtualizacao = s.IdUsuarioAtualizacao,
	d.IdDevedor = s.IdDevedor,
	d.DataNascimento = s.DataNascimento,
	d.SexoCliente = s.SexoCliente
From dbo.DevedoresInformacoesComplementares d
Inner join #DevedoresInformacoesComplementares s on s.IdDevedorInformacaoComplementar = d.IdDevedorInformacaoComplementar
Where
    Exists (Select d.DataInclusao, d.IdUsuarioInclusao, d.DataAtualizacao, d.IdUsuarioAtualizacao, d.IdDevedor, d.DataNascimento, d.SexoCliente
            Except
            Select s.DataInclusao, s.IdUsuarioInclusao, s.DataAtualizacao, s.IdUsuarioAtualizacao, s.IdDevedor, s.DataNascimento, s.SexoCliente);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into misitau.dbo.DevedoresInformacoesComplementares (
													IdDevedorInformacaoComplementar,
													DataInclusao,
													IdUsuarioInclusao,
													DataAtualizacao,
													IdUsuarioAtualizacao,
													IdDevedor,
													DataNascimento,
													SexoCliente
													)
Select distinct
	IdDevedorInformacaoComplementar,
	DataInclusao,
	IdUsuarioInclusao,
	DataAtualizacao,
	IdUsuarioAtualizacao,
	IdDevedor,
	DataNascimento,
	SexoCliente
From #DevedoresInformacoesComplementares a With(nolock)
Where
	Not exists (Select 1
				From misitau.dbo.DevedoresInformacoesComplementares b With(nolock)
				Where
					a.IdDevedorInformacaoComplementar = b.IdDevedorInformacaoComplementar);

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
    @NomeTabelaOrigem = 'cli.DevedoresInformacoesComplementares',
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
