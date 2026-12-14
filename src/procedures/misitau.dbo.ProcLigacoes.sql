/****** Object:  StoredProcedure [dbo].[ProcLigacoes]    Script Date: 14/12/2026 15:02:56 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   procedure [dbo].[ProcLigacoes] 
    @DataReprocessamento datetime2(3) = null  /* opcional: força releitura a partir desta data */
as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcLigacoes
    Origem: lig.Ligacoes
    Destino: dbo.Ligacoes
    Estratégia: Append: novos por chave (> UltimoId); primeira carga por data (DataInicioCarga); janela opcional de reprocessamento
    DataCriação: 24/07/2026
    Criado por: Leonardo Matheus talarico
    DataAtualização:
    Atualizado por:

    Descrição atualização: (Data, Atualizado por, Descrição, git)
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.Ligacoes',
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
        @LinhaErro int,
        @CargaDoDia bit;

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
    @DiasReprocessamento = DiasReprocessamento,
    @CargaDoDia = CargaDoDia
From etl.ControleCarga
Where
    NomeTabela = @NomeTabela;

If @@Rowcount = 0
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

/* Cópia do dia (CargaDoDia = 1): a primeira carga, após o expurgo, lê somente o dia atual e não o histórico */
If @CargaDoDia = 1
    Set @DataInicioCarga = Convert(date, @Agora);

/* Destino vazio (primeira carga, truncate manual ou expurgo) => recomeça do zero */
If Not exists (Select 1 From dbo.Ligacoes)
Begin
    Set @UltimoId = 0;
    Set @UltimaData = Coalesce(@DataReprocessamento, @DataInicioCarga);
End;

------------------------------> Criacao de tabelas temporarias

If Object_id('Tempdb..#Ligacoes') Is not null Drop table #Ligacoes;
Create table #Ligacoes (
    IdLigacao int,
    Chave varchar(256),
    IdDiscador tinyint,
    IdOrigemLigacao char(1),
    IdTelefoneLigacao int,
    DDDLigacao char(2),
    NumeroLigacao char(9),
    DataFinalizacao datetime,
    DataInicializacao datetime,
    IdUsuarioAllure int,
    IdUsuarioDiscador int,
    IdDevedor int
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

If @UltimoId = 0
Begin

    If @DataInicioCarga is null and @DataReprocessamento is null
        Throw 50002, 'Primeira carga: configure DataInicioCarga em etl.ControleCarga.', 1;

    --- | Primeira carga por data
    Insert into #Ligacoes With(Tablock) (
                                        IdLigacao,
                                        Chave,
                                        IdDiscador,
                                        IdOrigemLigacao,
                                        IdTelefoneLigacao,
                                        DDDLigacao,
                                        NumeroLigacao,
                                        DataFinalizacao,
                                        DataInicializacao,
                                        IdUsuarioAllure,
                                        IdUsuarioDiscador,
                                        IdDevedor
                                    )
    Select
        a.IdLigacao,
        a.Chave,
        a.IdDiscador,
        a.IdOrigemLigacao,
        a.IdTelefoneLigacao,
        a.DDDLigacao,
        a.NumeroLigacao,
        a.DataFinalizacao,
        a.DataInicializacao,
        a.IdUsuarioAllure,
        a.IdUsuarioDiscador,
        a.IdDevedor
    From lig.Ligacoes a
    Where
        a.DataInicializacao >= Coalesce(@DataReprocessamento, @DataInicioCarga);

    Set @LinhasOrigem += @@Rowcount;

End
Else
Begin

    --- | Registros novos
    Insert into #Ligacoes With(Tablock) (
                                        IdLigacao,
                                        Chave,
                                        IdDiscador,
                                        IdOrigemLigacao,
                                        IdTelefoneLigacao,
                                        DDDLigacao,
                                        NumeroLigacao,
                                        DataFinalizacao,
                                        DataInicializacao,
                                        IdUsuarioAllure,
                                        IdUsuarioDiscador,
                                        IdDevedor
                                    )
    Select
        a.IdLigacao,
        a.Chave,
        a.IdDiscador,
        a.IdOrigemLigacao,
        a.IdTelefoneLigacao,
        a.DDDLigacao,
        a.NumeroLigacao,
        a.DataFinalizacao,
        a.DataInicializacao,
        a.IdUsuarioAllure,
        a.IdUsuarioDiscador,
        a.IdDevedor
    From lig.Ligacoes a
    Where
        a.IdLigacao > @UltimoId;

    Set @LinhasOrigem += @@Rowcount;

    /* Janela opcional: relê registros recentes que podem ter sido alterados depois de carregados */
    If @DataReprocessamento is not null or @DiasReprocessamento > 0
    Begin

        --- | Janela de reprocessamento
        Insert into #Ligacoes With(Tablock) (
                                            IdLigacao,
                                            Chave,
                                            IdDiscador,
                                            IdOrigemLigacao,
                                            IdTelefoneLigacao,
                                            DDDLigacao,
                                            NumeroLigacao,
                                            DataFinalizacao,
                                            DataInicializacao,
                                            IdUsuarioAllure,
                                            IdUsuarioDiscador,
                                            IdDevedor
            )
        Select
            a.IdLigacao,
            a.Chave,
            a.IdDiscador,
            a.IdOrigemLigacao,
            a.IdTelefoneLigacao,
            a.DDDLigacao,
            a.NumeroLigacao,
            a.DataFinalizacao,
            a.DataInicializacao,
            a.IdUsuarioAllure,
            a.IdUsuarioDiscador,
            a.IdDevedor
        From lig.Ligacoes a
        Where
            a.DataInicializacao >= Coalesce(@DataReprocessamento, Dateadd(day, -@DiasReprocessamento, Convert(date, @Agora)))
            and a.IdLigacao <= @UltimoId;

        Set @LinhasOrigem += @@Rowcount;

    End;

End;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgLigacoes on #Ligacoes (IdLigacao);

------------------------------> Tratamento de orfaos (FK)

Set @Etapa = 'Tratamento de orfaos';

/* Registros cujo pai ainda não está no destino ficam para a próxima execução (watermark recua até eles) */
Select 
    @IdOrfaoMin = Min(s.IdLigacao)
From #Ligacoes s
Where
    (s.IdOrigemLigacao is not null 
    and Not exists (Select 1 
                    From dbo.OrigensLigacoes p 
                    Where 
                        p.IdOrigemLigacao = s.IdOrigemLigacao));

If @IdOrfaoMin is not null
Begin
    Delete s
    From #Ligacoes s
    Where
        (s.IdOrigemLigacao is not null 
        and Not exists (Select 1 
                        From dbo.OrigensLigacoes p 
                        Where 
                            p.IdOrigemLigacao = s.IdOrigemLigacao));

    Set @LinhasDescartadas = @@Rowcount;
End;

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Select 
    @NovoUltimoId = Max(IdLigacao) 
From #Ligacoes;

If @IdOrfaoMin is not null and @IdOrfaoMin - 1 < Isnull(@NovoUltimoId, @IdOrfaoMin)
    Set @NovoUltimoId = @IdOrfaoMin - 1;

Set @NovaUltimaData = null;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.Chave = s.Chave,
    d.IdDiscador = s.IdDiscador,
    d.IdOrigemLigacao = s.IdOrigemLigacao,
    d.IdTelefoneLigacao = s.IdTelefoneLigacao,
    d.DDDLigacao = s.DDDLigacao,
    d.NumeroLigacao = s.NumeroLigacao,
    d.DataFinalizacao = s.DataFinalizacao,
    d.DataInicializacao = s.DataInicializacao,
    d.IdUsuarioAllure = s.IdUsuarioAllure,
    d.IdUsuarioDiscador = s.IdUsuarioDiscador,
    d.IdDevedor = s.IdDevedor
From dbo.Ligacoes d
Inner join #Ligacoes s on s.IdLigacao = d.IdLigacao
Where
    Exists (Select s.Chave, s.IdDiscador, s.IdOrigemLigacao, s.IdTelefoneLigacao, s.DDDLigacao, s.NumeroLigacao, s.DataFinalizacao, s.DataInicializacao,
                   s.IdUsuarioAllure, s.IdUsuarioDiscador, s.IdDevedor
            Except
            Select d.Chave, d.IdDiscador, d.IdOrigemLigacao, d.IdTelefoneLigacao, d.DDDLigacao, d.NumeroLigacao, d.DataFinalizacao, d.DataInicializacao,
                   d.IdUsuarioAllure, d.IdUsuarioDiscador, d.IdDevedor);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into misitau.dbo.Ligacoes (
                                  IdLigacao,
                                  Chave,
                                  IdDiscador,
                                  IdOrigemLigacao,
                                  IdTelefoneLigacao,
                                  DDDLigacao,
                                  NumeroLigacao,
                                  DataFinalizacao,
                                  DataInicializacao,
                                  IdUsuarioAllure,
                                  IdUsuarioDiscador,
                                  IdDevedor
                                 )
Select
    a.IdLigacao,
    a.Chave,
    a.IdDiscador,
    a.IdOrigemLigacao,
    a.IdTelefoneLigacao,
    a.DDDLigacao,
    a.NumeroLigacao,
    a.DataFinalizacao,
    a.DataInicializacao,
    a.IdUsuarioAllure,
    a.IdUsuarioDiscador,
    a.IdDevedor
From #Ligacoes a With(nolock)
Where
    Not exists (Select 1
                From misitau.dbo.Ligacoes b With(nolock)
                Where
                 a.IdLigacao = b.IdLigacao);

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
    @NomeTabelaOrigem = 'lig.Ligacoes',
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
