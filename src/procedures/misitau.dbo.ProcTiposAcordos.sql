/****** Object:  StoredProcedure [dbo].[ProcTiposAcordos]    Script Date: 14/12/2026 13:09:30 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   procedure [dbo].[ProcTiposAcordos] as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcTiposAcordos
    Origem: glo.TiposAcordos
    Destino: dbo.TiposAcordos
    Estratégia: Completa (tabela de domínio pequena): lê toda a origem e faz upsert por chave
    DataCriação: 13/08/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização:
    Atualizado por:

    Descrição atualização: (Data, Atualizado por, Descrição, git)
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.TiposAcordos',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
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

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

Drop table if exists #TiposAcordos;
Create table #TiposAcordos (
    IdTipoAcordo tinyint,
    TipoAcordo varchar(32)
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Tabela de domínio: leitura completa (volume pequeno, pega também alterações de descrição)
Insert into #TiposAcordos With(Tablock) (
                                            IdTipoAcordo,
                                            TipoAcordo
                                        )
Select
    a.IdTipoAcordo,
    a.TipoAcordo
From cob.TiposAcordos a
Where
    1 = 1;

Set @LinhasOrigem = @@Rowcount;

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgTiposAcordos on #TiposAcordos (IdTipoAcordo);

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.TipoAcordo = s.TipoAcordo
From dbo.TiposAcordos d
Inner join #TiposAcordos s on s.IdTipoAcordo = d.IdTipoAcordo
Where
    Exists (Select s.TipoAcordo
            Except
            Select d.TipoAcordo);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into dbo.TiposAcordos (
                                IdTipoAcordo,
                                TipoAcordo
                            )
Select
    s.IdTipoAcordo,
    s.TipoAcordo
From #TiposAcordos s
Where
    Not exists (Select 1
                From dbo.TiposAcordos d
                Where
                    d.IdTipoAcordo = s.IdTipoAcordo);

Set @LinhasInseridas = @@Rowcount;

--- | Atualiza controle de carga na mesma transação

Update etl.ControleCarga
Set DataUltimaCarga = log.FnDataHoraAtual(),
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
    @NomeTabelaOrigem = 'glo.TiposAcordos',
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