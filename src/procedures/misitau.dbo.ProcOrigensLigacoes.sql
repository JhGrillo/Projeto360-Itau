/****** Object:  StoredProcedure [dbo].[ProcOrigensLigacoes]    Script Date: 14/12/2026 13:07:17 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [dbo].[ProcOrigensLigacoes] as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcOrigensLigacoes
    Origem: lig.OrigensLigacoes
    Destino: dbo.OrigensLigacoes
    Estratégia: Completa (tabela de domínio pequena): lê toda a origem e faz upsert por chave
    DataCriação: 24/07/2026
    Criado por: Leonardo Matheus Talarico
    DataAtualização:
    Atualizado por:

    Descrição atualização: (Data, Atualizado por, Descrição, git)
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.OrigensLigacoes',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @UltimoId bigint = 0,
        @NovoUltimoId bigint,
        @NovaUltimaData datetime2(3),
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

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

Drop table if exists #OrigensLigacoes;
Create table #OrigensLigacoes (
    IdOrigemLigacao char(1),
    OrigemLigacao varchar(32),
    CodigoReferencia varchar(8)
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Tabela de domínio: leitura completa (volume pequeno, pega também alterações de descrição)
Insert into #OrigensLigacoes With(Tablock) (
                                            IdOrigemLigacao,
                                            OrigemLigacao,
                                            CodigoReferencia
                                        )
Select
    a.IdOrigemLigacao,
    a.OrigemLigacao,
    a.CodigoReferencia
From lig.OrigensLigacoes a
Where
    1 = 1;

Set @LinhasOrigem += @@Rowcount;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgOrigensLigacoes on #OrigensLigacoes (IdOrigemLigacao);

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Set @NovoUltimoId = null; /* chave char(1): sem watermark */


Set @NovaUltimaData = null;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.OrigemLigacao = s.OrigemLigacao,
    d.CodigoReferencia = s.CodigoReferencia
From dbo.OrigensLigacoes d
Inner join #OrigensLigacoes s on s.IdOrigemLigacao = d.IdOrigemLigacao
Where
    Exists (Select s.OrigemLigacao, s.CodigoReferencia
            Except
            Select d.OrigemLigacao, d.CodigoReferencia);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into dbo.OrigensLigacoes (
                                    IdOrigemLigacao,
                                    OrigemLigacao,
                                    CodigoReferencia
                                )
Select
    s.IdOrigemLigacao,
    s.OrigemLigacao,
    s.CodigoReferencia
From #OrigensLigacoes s
Where
    Not exists (Select 1 
                From dbo.OrigensLigacoes d 
                Where 
                    d.IdOrigemLigacao = s.IdOrigemLigacao);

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
    @NomeTabelaOrigem = 'lig.OrigensLigacoes',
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