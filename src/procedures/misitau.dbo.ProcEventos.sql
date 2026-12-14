/****** Object:  StoredProcedure [dbo].[ProcEventos]    Script Date: 14/12/2026 15:02:37 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   procedure [dbo].[ProcEventos] 
    @DataReprocessamento datetime2(3) = null  /* opcional: força releitura a partir desta data */
as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcEventos
    Origem: oco.Eventos
    Destino: dbo.Eventos
    Estratégia: Append: novos por chave (> UltimoId); primeira carga por data (DataInicioCarga); janela opcional de reprocessamento
    DataCriação: 24/07/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização:
    Atualizado por:

    Descrição atualização: (Data, Atualizado por, Descrição, git)
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.Eventos',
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
If Not exists (Select 1 From dbo.Eventos)
Begin
    Set @UltimoId = 0;
    Set @UltimaData = Coalesce(@DataReprocessamento, @DataInicioCarga);
End;

------------------------------> Criacao das tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

If Object_id('Tempdb..#Eventos') Is not null Drop table #Eventos;
Create table #Eventos (
    IdEvento int,
    IdDevedor int,
    IdTitulo int,
    IdParcela int,
    IdTipoEvento smallint,
    IdOrigem tinyint,
    IdLigacao int,
    DataEvento datetime,
    DataComplementar datetime,
    Complemento varchar(max),
    DataInclusao datetime,
    IdUsuarioInclusao int,
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

If @UltimoId = 0
Begin

    If @DataInicioCarga is null and @DataReprocessamento is null
        Throw 50002, 'Primeira carga: configure DataInicioCarga em etl.ControleCarga.', 1;

--- | Primeira carga por data
    Insert into #Eventos With(Tablock) (
                                        IdEvento,
                                        IdDevedor,
                                        IdTitulo,
                                        IdParcela,
                                        IdTipoEvento,
                                        IdOrigem,
                                        IdLigacao,
                                        DataEvento,
                                        DataComplementar,
                                        Complemento,
                                        IdUsuarioInclusao
                                    )
    Select
        a.IdEvento,
        a.IdDevedor,
        a.IdTitulo,
        a.IdParcela,
        a.IdTipoEvento,
        a.IdOrigem,
        a.IdLigacao,
        a.DataEvento,
        a.DataComplementar,
        a.Complemento,
        a.IdUsuarioInclusao
    From oco.Eventos a
    Where
        a.DataEvento >= Coalesce(@DataReprocessamento, @DataInicioCarga);

    Set @LinhasOrigem += @@Rowcount;

End
Else
Begin

    --- | Registros novos
    Insert into #Eventos With(Tablock) (
                                        IdEvento,
                                        IdDevedor,
                                        IdTitulo,
                                        IdParcela,
                                        IdTipoEvento,
                                        IdOrigem,
                                        IdLigacao,
                                        DataEvento,
                                        DataComplementar,
                                        Complemento,
                                        IdUsuarioInclusao
                                    )
    Select
        a.IdEvento,
        a.IdDevedor,
        a.IdTitulo,
        a.IdParcela,
        a.IdTipoEvento,
        a.IdOrigem,
        a.IdLigacao,
        a.DataEvento,
        a.DataComplementar,
        a.Complemento,
        a.IdUsuarioInclusao
    From oco.Eventos a
    Where
        a.IdEvento > @UltimoId;

    Set @LinhasOrigem += @@Rowcount;

    /* Janela opcional: relê registros recentes que podem ter sido alterados depois de carregados */
    If @DataReprocessamento is not null or @DiasReprocessamento > 0
    Begin

        --- | Janela de reprocessamento
        Insert into #Eventos With(Tablock) (
                                            IdEvento,
                                            IdDevedor,
                                            IdTitulo,
                                            IdParcela,
                                            IdTipoEvento,
                                            IdOrigem,
                                            IdLigacao,
                                            DataEvento,
                                            DataComplementar,
                                            Complemento,
                                            IdUsuarioInclusao
                                        )
        Select
            a.IdEvento,
            a.IdDevedor,
            a.IdTitulo,
            a.IdParcela,
            a.IdTipoEvento,
            a.IdOrigem,
            a.IdLigacao,
            a.DataEvento,
            a.DataComplementar,
            a.Complemento,
            a.IdUsuarioInclusao
        From oco.Eventos a
        Where
            a.DataEvento >= Coalesce(@DataReprocessamento, Dateadd(day, -@DiasReprocessamento, Convert(date, @Agora)))
            and a.IdEvento <= @UltimoId;

        Set @LinhasOrigem += @@Rowcount;

    End;

End;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgEventos on #Eventos (IdEvento);

------------------------------> Tratamento de orfaos (FK)

Set @Etapa = 'Tratamento de orfaos';

/* Registros cujo pai ainda não está no destino ficam para a próxima execução (watermark recua até eles) */
Select 
    @IdOrfaoMin = Min(s.IdEvento)
From #Eventos s
Where
    (s.IdTipoEvento is not null 
     and Not exists (Select 1
                     From dbo.TiposEventos p 
                     Where 
                        p.IdTipoEvento = s.IdTipoEvento));

If @IdOrfaoMin is not null
Begin
    Delete s
    From #Eventos s
    Where
        (s.IdTipoEvento is not null 
         and Not exists (Select 1 
                         From dbo.TiposEventos p 
                         Where 
                            p.IdTipoEvento = s.IdTipoEvento));

    Set @LinhasDescartadas = @@Rowcount;
End;

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Select 
    @NovoUltimoId = Max(IdEvento) 
From #Eventos;

If @IdOrfaoMin is not null and @IdOrfaoMin - 1 < Isnull(@NovoUltimoId, @IdOrfaoMin)
    Set @NovoUltimoId = @IdOrfaoMin - 1;

Set @NovaUltimaData = null;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.IdDevedor = s.IdDevedor,
    d.IdTitulo = s.IdTitulo,
    d.IdParcela = s.IdParcela,
    d.IdTipoEvento = s.IdTipoEvento,
    d.IdOrigem = s.IdOrigem,
    d.IdLigacao = s.IdLigacao,
    d.DataEvento = s.DataEvento,
    d.DataComplementar = s.DataComplementar,
    d.Complemento = s.Complemento,
    d.IdUsuarioInclusao = s.IdUsuarioInclusao
From dbo.Eventos d
Inner join #Eventos s on s.IdEvento = d.IdEvento
Where
    Exists (Select s.IdDevedor, s.IdTitulo, s.IdParcela, s.IdTipoEvento, s.IdOrigem, s.IdLigacao, s.DataEvento, s.DataComplementar,
                   s.Complemento, s.IdUsuarioInclusao
            Except
            Select d.IdDevedor, d.IdTitulo, d.IdParcela, d.IdTipoEvento, d.IdOrigem, d.IdLigacao, d.DataEvento, d.DataComplementar,
                   d.Complemento, d.IdUsuarioInclusao);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into dbo.Eventos (
                    IdEvento,
                    IdDevedor,
                    IdTitulo,
                    IdParcela,
                    IdTipoEvento,
                    IdOrigem,
                    IdLigacao,
                    DataEvento,
                    DataComplementar,
                    Complemento,
                    DataInclusao,
                    IdUsuarioInclusao
                    )
Select
    IdEvento,
    IdDevedor,
    IdTitulo,
    IdParcela,
    IdTipoEvento,
    IdOrigem,
    IdLigacao,
    DataEvento,
    DataComplementar,
    Complemento,
    DataInclusao,
    IdUsuarioInclusao
From #Eventos a With(nolock)
Where
    Not exists (Select 1
                From dbo.Eventos b With(nolock)
                Where
                    a.IdEvento = b.IdEvento);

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
    @NomeTabelaOrigem = 'oco.Eventos',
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
