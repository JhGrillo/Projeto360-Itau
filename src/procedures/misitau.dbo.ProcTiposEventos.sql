/****** Object:  StoredProcedure [dbo].[ProcTiposEventos]    Script Date: 14/12/2026 13:09:42 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   procedure [dbo].[ProcTiposEventos] as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcTiposEventos
    Origem: glo.TiposEventos
    Destino: dbo.TiposEventos
    Estratégia: Completa (tabela de domínio pequena): lê toda a origem e faz upsert por chave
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
        @NomeTabela varchar(128) = 'dbo.TiposEventos',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @UltimoId bigint = 0,
        @NovoUltimoId bigint,
        @UltimaData datetime2(3),
        @NovaUltimaData datetime2(3),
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

------------------------------> Criacao das tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

--- | Tipo ocorrências

If Object_id('Tempdb..#TiposEventos') Is not null Drop table #TiposEventos;
Create table #TiposEventos (
    IdTipoEvento smallint,
    IdSegmentacao char(1),
    CodigoEvento varchar(32),
    TipoEvento varchar(64),
    DataComplementar char(1),
    ExigeComplemento char(1),
    Sistema char(1),
    IdClassificacao tinyint
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Tabela de domínio: leitura completa (volume pequeno, pega também alterações de descrição)
Insert into #TiposEventos With(Tablock) (
                                        IdTipoEvento,
                                        IdSegmentacao,
                                        CodigoEvento,
                                        TipoEvento,
                                        DataComplementar,
                                        ExigeComplemento,
                                        Sistema,
                                        IdClassificacao
                                        )
Select
    IdTipoEvento,
    IdSegmentacao,
    CodigoEvento,
    TipoEvento,
    DataComplementar,
    ExigeComplemento,
    Sistema,
    IdClassificacao
From glo.TiposEventos a
Where
    1 = 1;

Set @LinhasOrigem += @@Rowcount;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgTiposEventos on #TiposEventos (IdTipoEvento);

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Set @NovoUltimoId = null;


Set @NovaUltimaData = null;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.CodigoEvento = s.CodigoEvento,
    d.TipoEvento = s.TipoEvento,
    d.Sistema = s.Sistema,
    d.IdClassificacao = s.IdClassificacao
From dbo.TiposEventos d
Inner join #TiposEventos s on s.IdTipoEvento = d.IdTipoEvento
Where
    Exists (Select s.CodigoEvento, s.TipoEvento, s.Sistema, s.IdClassificacao
            Except
            Select d.CodigoEvento, d.TipoEvento, d.Sistema, d.IdClassificacao);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into dbo.TiposEventos (
                            IdTipoEvento,
                            CodigoEvento,
                            TipoEvento,
                            Sistema,
                            IdClassificacao
                        )
Select
    s.IdTipoEvento,
    s.CodigoEvento,
    s.TipoEvento,
    s.Sistema,
    s.IdClassificacao
From #TiposEventos s
Where
    Not exists (Select 1 
                From dbo.TiposEventos d 
                Where 
                    d.IdTipoEvento = s.IdTipoEvento);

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
    @NomeTabelaOrigem = 'glo.TiposEventos',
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
                     