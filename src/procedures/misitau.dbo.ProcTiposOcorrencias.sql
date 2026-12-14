/****** Object:  StoredProcedure [dbo].[ProcTiposOcorrencias]    Script Date: 14/12/2026 13:10:38 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   procedure [dbo].[ProcTiposOcorrencias] as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcTiposOcorrencias
    Origem: glo.TiposOcorrencias
    Destino: dbo.TiposOcorrencias
    Estratégia: Completa (tabela de domínio pequena): lê toda a origem e faz upsert por chave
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
        @NomeTabela varchar(128) = 'dbo.TiposOcorrencias',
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

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

Drop table if exists #TiposOcorrencias;
Create table #TiposOcorrencias (
    IdTipoOcorrencia smallint,
    IdSegmentacao char(1),
    CodigoOcorrencia varchar(32),
    TipoOcorrencia varchar(64),
    DataComplementar char(1),
    ExigeComplemento char(1),
    Sistema char(1),
    IdClassificacao tinyint
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Tabela de domínio: leitura completa (volume pequeno, pega também alterações de descrição)
Insert into #TiposOcorrencias With(Tablock) (
                                            IdTipoOcorrencia,
                                            IdSegmentacao,
                                            CodigoOcorrencia,
                                            TipoOcorrencia,
                                            DataComplementar,
                                            ExigeComplemento,
                                            Sistema,
                                            IdClassificacao
                                           )
Select
    a.IdTipoOcorrencia,
    a.IdSegmentacao,
    a.CodigoOcorrencia,
    a.TipoOcorrencia,
    a.DataComplementar,
    a.ExigeComplemento,
    a.Sistema,
    a.IdClassificacao
From glo.TiposOcorrencias a
Where
    1 = 1;

Set @LinhasOrigem += @@Rowcount;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgTiposOcorrencias on #TiposOcorrencias (IdTipoOcorrencia);

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Set @NovoUltimoId = null;

Set @NovaUltimaData = null;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update a
Set a.IdSegmentacao = b.IdSegmentacao,
    a.CodigoOcorrencia = b.CodigoOcorrencia,
    a.TipoOcorrencia = b.TipoOcorrencia,
    a.DataComplementar = b.DataComplementar,
    a.ExigeComplemento = b.ExigeComplemento,
    a.Sistema = b.Sistema,
    a.IdClassificacao = b.IdClassificacao
From dbo.TiposOcorrencias a
Inner join #TiposOcorrencias b on b.IdTipoOcorrencia = a.IdTipoOcorrencia
Where
    Exists (Select b.CodigoOcorrencia, b.TipoOcorrencia, b.Sistema, b.IdClassificacao
            Except
            Select a.CodigoOcorrencia, a.TipoOcorrencia, a.Sistema, a.IdClassificacao);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into misitau.dbo.TiposOcorrencias (
                                    IdTipoOcorrencia,
                                    IdSegmentacao,
                                    CodigoOcorrencia,
                                    TipoOcorrencia,
                                    DataComplementar,
                                    ExigeComplemento,
                                    Sistema,
                                    IdClassificacao
                                    )
Select
    IdTipoOcorrencia,
    IdSegmentacao,
    CodigoOcorrencia,
    TipoOcorrencia,
    DataComplementar,
    ExigeComplemento,
    Sistema,
    IdClassificacao
From #TiposOcorrencias a With(nolock)
Where
    Not exists (Select 1
                From misitau.dbo.TiposOcorrencias b With(nolock)
                Where
                    a.IdTipoOcorrencia = b.IdTipoOcorrencia);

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
    @NomeTabelaOrigem = 'glo.TiposOcorrencias',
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