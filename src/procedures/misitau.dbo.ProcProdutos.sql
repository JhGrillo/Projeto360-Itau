/****** Object:  StoredProcedure [dbo].[ProcProdutos]    Script Date: 14/12/2026 13:08:16 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [dbo].[ProcProdutos] as 

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcProdutos
    Origem: glo.Produtos
    Destino: dbo.Produtos
    Estratégia: Completa (tabela de domínio pequena): lê toda a origem e faz upsert por chave
    DataCriação: 24/07/2026
    Criado por: Leonardo Matheus talarico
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
        @NomeTabela varchar(128) = 'dbo.Produtos',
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

Drop table if exists #Produtos;
Create table #Produtos (
    IdProduto int,
    Produto varchar(64),
    CodigoReferencia varchar(16)
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Tabela de domínio: leitura completa (volume pequeno, pega também alterações de descrição)
Insert into #Produtos With(Tablock) (
                                        IdProduto,
                                        Produto,
                                        CodigoReferencia
                                    )
Select
    a.IdProduto,
    a.Produto,
    a.CodigoReferencia
From glo.Produtos a
Where
    1 = 1;

Set @LinhasOrigem += @@Rowcount;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgProdutos on #Produtos (IdProduto);

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Set @NovoUltimoId = null;


Set @NovaUltimaData = null;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.Produto = s.Produto,
    d.CodigoReferencia = s.CodigoReferencia
From dbo.Produtos d
Inner join #Produtos s on s.IdProduto = d.IdProduto
Where
    Exists (Select s.Produto, s.CodigoReferencia
            Except
            Select d.Produto, d.CodigoReferencia);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into dbo.Produtos (
                            IdProduto,
                            Produto,
                            CodigoReferencia
                        )
Select
    s.IdProduto,
    s.Produto,
    s.CodigoReferencia
From #Produtos s
Where
    Not exists (Select 1 
                From dbo.Produtos d 
                Where 
                    d.IdProduto = s.IdProduto);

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
    @NomeTabelaOrigem = 'glo.Produtos',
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