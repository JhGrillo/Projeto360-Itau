/****** Object:  StoredProcedure [dbo].[ProcPropensao]    Script Date: 14/12/2026 13:08:40 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [dbo].[ProcPropensao] 
    @DataReprocessamento datetime2(3) = null  /* opcional: força releitura a partir desta data */ 
as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcPropensao
    Origem: cli.Propensao
    Destino: dbo.Propensao
    Estratégia: Incremental: novos por chave (> UltimoId) + alterados por DataAtualizacao (>= watermark - margem), upsert
    DataCriação: 31/07/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização:
    Atualizado por:

    Descrição atualização: (Data, Atualizado por, Descrição, git)
*/

------------------------------> Definições de variaveis e controles de ambiente

Set nocount on;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.Propensao',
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
Exec misitau.[log].ProcControles
    @TipoLog = 'Execucao',
    @NomeProcedure = @NomeProcedure,
    @StatusExecucao = 'Executando',
    @IdExecucao = @IdExecucao Output;

Begin try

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
If Not exists (Select 1 From dbo.Propensao)
Begin
    Set @UltimoId = 0;
    Set @UltimaData = Coalesce(@DataReprocessamento, @DataInicioCarga);
End;

------------------------------> Criacao das tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

--- | Propensao

If Object_id('Tempdb..#Propensao') Is not null Drop table #Propensao;
Create table #Propensao (
    IdPropensao int,
    IdTitulo int,
    Cluster varchar(12),
    DataAtualizacao datetime
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Registros novos (chave maior que a última carregada)
Insert into #Propensao With(Tablock)(
                                     IdPropensao,
                                     IdTitulo,
                                     Cluster,
                                     DataAtualizacao
                                    )
Select
    IdPropensao,
    IdTitulo,
    Cluster,
    DataAtualizacao
From misitau.cli.Propensao a
Where
    a.IdPropensao > @UltimoId;

If @UltimaData is not null
Begin

    --- | Registros já carregados que foram alterados na origem
    Insert into #Propensao With(Tablock) (
                                          IdPropensao,
                                          IdTitulo,
                                          Cluster,
                                          DataAtualizacao
                                         )
    Select
        IdPropensao,
        IdTitulo,
        Cluster,
        DataAtualizacao
    From cli.Propensao a
    Where
        a.DataAtualizacao >= @UltimaData
        and a.IdPropensao <= @UltimoId;

    Set @LinhasOrigem += @@Rowcount;

End;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgPropensao on #Propensao (IdPropensao);

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Select 
    @NovoUltimoId = Max(IdPropensao) 
From #Propensao;

If @IdOrfaoMin is not null and @IdOrfaoMin - 1 < Isnull(@NovoUltimoId, @IdOrfaoMin)
    Set @NovoUltimoId = @IdOrfaoMin - 1;

Select 
    @NovaUltimaData = Max(DataAtualizacao)
From #Propensao
Where
    DataAtualizacao <= Dateadd(day, 1, @Agora); /* ignora datas futuras inválidas */

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.IdTitulo = s.IdTitulo,
    d.Cluster = s.Cluster,
    d.DataAtualizacao = s.DataAtualizacao
From dbo.Propensao d
Inner join #Propensao s on s.IdPropensao = d.IdPropensao
Where
    Exists (Select s.IdPropensao, s.IdTitulo, s.Cluster, s.DataAtualizacao
            Except
            Select d.IdPropensao, d.IdTitulo, d.Cluster, d.DataAtualizacao);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into misitau.dbo.Propensao (
                                    IdPropensao,
                                    IdTitulo,
                                    Cluster,
                                    DataAtualizacao
                                  )
Select distinct
    IdPropensao,
    IdTitulo,
    Cluster,
    DataAtualizacao
From #Propensao a With(nolock)
Where
    Not exists (Select 1
                From misitau.dbo.Propensao b With(nolock)
                Where
                 a.IdPropensao = b.IdPropensao);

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

------------------------------> Atualizacao de estatisticas

Set @Etapa = 'Atualizacao de estatisticas';

/* Atualiza quando a modificação acumulada passa de 10% das linhas */
If Exists (Select 1
           From sys.stats a
           Cross apply sys.dm_db_stats_properties(a.object_id, a.stats_id) b
           Where
               a.object_id = Object_id(@NomeTabela)
               and b.modification_counter >= b.rows * 0.10)
    Update statistics dbo.Propensao With sample 10 percent;

------------------------------> Controles de log

Set @Etapa = 'Controles de log';

/* Grava volumetria controles de log (LinhasDescartadas registra os títulos marcados como retirados) */
Exec log.ProcControles
    @TipoLog = 'Volumetria',
    @IdExecucao = @IdExecucao,
    @NomeTabelaOrigem = 'dbo.Propensao',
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