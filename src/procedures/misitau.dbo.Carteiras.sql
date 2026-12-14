/****** Object:  StoredProcedure [dbo].[ProcCarteiras]    Script Date: 14/12/2026 11:57:38 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER procedure [dbo].[ProcCarteiras]
as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcCarteiras
    Origem: glo.Carteiras
    Destino: dbo.Carteiras
    Estratégia: Completa (tabela de domínio pequena): lê toda a origem e faz upsert por chave
    DataCriação: 27/07/2026
    Criado por: João Henrique Cavalheiro Grillo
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
        @NomeTabela varchar(128) = 'dbo.Carteiras',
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
Exec log.ProcControles
    @TipoLog = 'Execucao',
    @NomeProcedure = @NomeProcedure,
    @StatusExecucao = 'Executando',
    @IdExecucao = @IdExecucao Output;

Begin try

------------------------------> Leitura de parametros

Set @Etapa = 'Leitura de parametros';

If not exists (Select 1 From etl.Clientes)
    Throw 50003, 'Nenhum cliente cadastrado em etl.Clientes.', 1;

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

--- | Usuarios

If Object_id('Tempdb..#Carteiras') Is not null Drop table #Carteiras;
Create table #Carteiras (
    IdCarteira smallint,
    IdCliente smallint,
    CodigoReferencia smallint,
    Carteira varchar(64),
    RazaoSocial varchar(128)
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Insere novos usuarios e atualizados
Insert into #Carteiras With(Tablock) (
                                      IdCarteira,
                                      IdCliente,
                                      CodigoReferencia,
                                      Carteira,
                                      RazaoSocial
                                      )
Select
    a.IdCarteira,
    a.IdCliente,
    a.CodigoReferencia,
    a.Carteira,
    a.RazaoSocial
From misitau.glo.Carteiras a
Where
    Exists (Select 1
            From etl.Clientes c
            Where
                c.IdCliente = a.IdCliente);

Set @LinhasOrigem = @@RowCount;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgCarteiras on #Carteiras (IdCarteira);

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Set @NovoUltimoId = null;

Set @NovaUltimaData = null;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.IdCliente = s.IdCliente,
    d.CodigoReferencia = s.CodigoReferencia,
    d.Carteira = s.Carteira,
    d.RazaoSocial = s.RazaoSocial
From dbo.Carteiras d
Inner join #Carteiras s on s.IdCarteira = d.IdCarteira
Where
    Exists (Select s.IdCliente, s.CodigoReferencia, s.Carteira, s.RazaoSocial
            Except
            Select d.IdCliente, d.CodigoReferencia, d.Carteira, d.RazaoSocial);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into misitau.dbo.Carteiras (
                                IdCarteira,
                                IdCliente,
                                CodigoReferencia,
                                Carteira,
                                RazaoSocial
                                )
Select distinct
    IdCarteira,
    IdCliente,
    CodigoReferencia,
    Carteira,
    RazaoSocial
From #Carteiras a With(nolock)
Where
    Not exists (Select 1
                From misitau.dbo.Carteiras b With(nolock)
                Where
                    a.IdCarteira = b.IdCarteira);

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
    @NomeTabelaOrigem = 'glo.Carteiras',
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


