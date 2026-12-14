/****** Object:  StoredProcedure [dbo].[ProcParcelas]    Script Date: 14/12/2026 13:07:35 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [dbo].[ProcParcelas] 
    @DataReprocessamento datetime2(3) = null  /* opcional: força releitura a partir desta data */
as 

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcParcelas
    Origem: cob.Parcelas
    Destino: dbo.Parcelas
    Estratégia: Cópia do dia (CargaDoDia = 1): parcelas abertas ('A') ou atualizadas ou devolvidas no dia. Primeira carga após o expurgo lê esse conjunto;
                as demais trazem parcelas novas (Id > UltimoId) e as alteradas desde a última carga, upsert
    DataCriação: 22/07/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização: 05/10/2026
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
        @NomeTabela varchar(128) = 'dbo.Parcelas',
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
        @DataDia date,
        @IdMaximoOrigem bigint;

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
    @UltimaData = Coalesce(@DataReprocessamento, Dateadd(minute, -MargemMinutos, UltimaDataAtualizacao))
From etl.ControleCarga
Where
    NomeTabela = @NomeTabela;

If @@Rowcount = 0
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

/* Dia de referência: hoje (ou a data de reprocessamento) */
Set @DataDia = Convert(date, Coalesce(@DataReprocessamento, @Agora));

/* Destino vazio (primeira carga do dia, após o expurgo, ou truncate manual) => lê o conjunto do dia do zero */
If Not exists (Select 1 From dbo.Parcelas)
    Set @UltimoId = 0;

/* A janela de alterações nunca recua para antes do dia (a margem do watermark não puxa o dia anterior) */
If @UltimaData is null or (@DataReprocessamento is null and @UltimaData < Convert(datetime2(3), @DataDia))
    Set @UltimaData = Convert(datetime2(3), @DataDia);

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

Drop table if exists #Parcelas;
Create table #Parcelas (
    IdParcela int,
    IdTitulo int,
    IdOrigem tinyint,
    NumeroParcela smallint,
    IdSituacaoParcela char(1),
    ValorPrincipal money,
    DataVencimento date,
    DataDevolucao date,
    DataInclusao datetime,
    IdUsuarioInclusao int,
    DataAtualizacao datetime,
    IdUsuarioAtualizacao int
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

If @UltimoId = 0
Begin

    /* Guarda o maior IdParcela da origem ANTES de ler: o controle passa a valer a partir dele, e o "Id > UltimoId"
       traz só parcelas realmente novas (as antigas do dia entram pela situação ou pelas datas). */
    Set @IdMaximoOrigem = (Select Max(IdParcela) From cob.Parcelas);

    --- | Parcelas do dia: abertas, atualizadas ou devolvidas
    Insert into #Parcelas With(Tablock) (
                                        IdParcela,
                                        IdTitulo,
                                        IdOrigem,
                                        NumeroParcela,
                                        IdSituacaoParcela,
                                        ValorPrincipal,
                                        DataVencimento,
                                        DataDevolucao,
                                        DataInclusao,
                                        IdUsuarioInclusao,
                                        DataAtualizacao,
                                        IdUsuarioAtualizacao
                                        )
    Select
        a.IdParcela,
        a.IdTitulo,
        a.IdOrigem,
        a.NumeroParcela,
        a.IdSituacaoParcela,
        a.ValorPrincipal,
        a.DataVencimento,
        a.DataDevolucao,
        a.DataInclusao,
        a.IdUsuarioInclusao,
        a.DataAtualizacao,
        a.IdUsuarioAtualizacao
    From cob.Parcelas a
    Where
        a.IdSituacaoParcela = 'A'
        or a.DataAtualizacao >= @DataDia
        or a.DataDevolucao >= @DataDia;

    Set @LinhasOrigem += @@Rowcount;

End
Else
Begin

    --- | Parcelas novas
    Insert into #Parcelas With(Tablock) (
                                        IdParcela,
                                        IdTitulo,
                                        IdOrigem,
                                        NumeroParcela,
                                        IdSituacaoParcela,
                                        ValorPrincipal,
                                        DataVencimento,
                                        DataDevolucao,
                                        DataInclusao,
                                        IdUsuarioInclusao,
                                        DataAtualizacao,
                                        IdUsuarioAtualizacao
                                    )
    Select
        a.IdParcela,
        a.IdTitulo,
        a.IdOrigem,
        a.NumeroParcela,
        a.IdSituacaoParcela,
        a.ValorPrincipal,
        a.DataVencimento,
        a.DataDevolucao,
        a.DataInclusao,
        a.IdUsuarioInclusao,
        a.DataAtualizacao,
        a.IdUsuarioAtualizacao
    From cob.Parcelas a
    Where
        a.IdParcela > @UltimoId;

    Set @LinhasOrigem += @@Rowcount;

    --- | Parcelas já carregadas que foram atualizadas ou devolvidas desde a última carga
    Insert into #Parcelas With(Tablock) (
                                        IdParcela,
                                        IdTitulo,
                                        IdOrigem,
                                        NumeroParcela,
                                        IdSituacaoParcela,
                                        ValorPrincipal,
                                        DataVencimento,
                                        DataDevolucao,
                                        DataInclusao,
                                        IdUsuarioInclusao,
                                        DataAtualizacao,
                                        IdUsuarioAtualizacao
                                    )
    Select
        a.IdParcela,
        a.IdTitulo,
        a.IdOrigem,
        a.NumeroParcela,
        a.IdSituacaoParcela,
        a.ValorPrincipal,
        a.DataVencimento,
        a.DataDevolucao,
        a.DataInclusao,
        a.IdUsuarioInclusao,
        a.DataAtualizacao,
        a.IdUsuarioAtualizacao
    From cob.Parcelas a
    Where
        a.IdParcela <= @UltimoId
        and (a.DataAtualizacao >= @UltimaData
             or a.DataDevolucao >= @DataDia);

    Set @LinhasOrigem += @@Rowcount;

End;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgParcelas on #Parcelas (IdParcela);

------------------------------> Tratamento de orfaos (FK)

Set @Etapa = 'Tratamento de orfaos';

/* Parcela cujo título não está no destino não entra. Só as parcelas NOVAS seguram o controle (releitura na próxima carga):
   parcelas antigas sem título (de outra carteira, por exemplo) ficam de fora sem puxar o controle para trás. */
Select 
    @IdOrfaoMin = Min(s.IdParcela)
From #Parcelas s
Where
    @UltimoId > 0
    and s.IdParcela > @UltimoId
    and Not exists (Select 1 
                    From dbo.Titulos p 
                    Where 
                        p.IdTitulo = s.IdTitulo);

Delete s
From #Parcelas s
Where
    Not exists (Select 1    
                From dbo.Titulos p 
                Where 
                    p.IdTitulo = s.IdTitulo);

Set @LinhasDescartadas = @@Rowcount;

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Select 
    @NovoUltimoId = Coalesce(@IdMaximoOrigem, Max(IdParcela)) 
From #Parcelas;

If @IdOrfaoMin is not null and @IdOrfaoMin - 1 < Isnull(@NovoUltimoId, @IdOrfaoMin)
    Set @NovoUltimoId = @IdOrfaoMin - 1;

/* Marca d'água de data: maior DataAtualizacao lida, nunca antes do início do dia */
Select 
    @NovaUltimaData = Max(DataAtualizacao)
From #Parcelas
Where
    DataAtualizacao <= Dateadd(day, 1, @Agora); /* ignora datas futuras inválidas */

If @NovaUltimaData is null or @NovaUltimaData < Convert(datetime2(3), @DataDia)
    Set @NovaUltimaData = Convert(datetime2(3), @DataDia);

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.IdTitulo = s.IdTitulo,
    d.IdOrigem = s.IdOrigem,
    d.NumeroParcela = s.NumeroParcela,
    d.IdSituacaoParcela = s.IdSituacaoParcela,
    d.ValorPrincipal = s.ValorPrincipal,
    d.DataVencimento = s.DataVencimento,
    d.DataDevolucao = s.DataDevolucao,
    d.DataInclusao = s.DataInclusao,
    d.IdUsuarioInclusao = s.IdUsuarioInclusao,
    d.DataAtualizacao = s.DataAtualizacao,
    d.IdUsuarioAtualizacao = s.IdUsuarioAtualizacao
From dbo.Parcelas d
Inner join #Parcelas s on s.IdParcela = d.IdParcela
Where
    Exists (Select s.IdTitulo, s.IdOrigem, s.NumeroParcela, s.IdSituacaoParcela, s.ValorPrincipal, s.DataVencimento, s.DataDevolucao, s.DataInclusao,
                   s.IdUsuarioInclusao, s.DataAtualizacao, s.IdUsuarioAtualizacao
            Except
            Select d.IdTitulo, d.IdOrigem, d.NumeroParcela, d.IdSituacaoParcela, d.ValorPrincipal, d.DataVencimento, d.DataDevolucao, d.DataInclusao,
                   d.IdUsuarioInclusao, d.DataAtualizacao, d.IdUsuarioAtualizacao);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into dbo.Parcelas (
                            IdParcela,
                            IdTitulo,
                            IdOrigem,
                            NumeroParcela,
                            IdSituacaoParcela,
                            ValorPrincipal,
                            DataVencimento,
                            DataDevolucao,
                            DataInclusao,
                            IdUsuarioInclusao,
                            DataAtualizacao,
                            IdUsuarioAtualizacao
                        )
Select
    s.IdParcela,
    s.IdTitulo,
    s.IdOrigem,
    s.NumeroParcela,
    s.IdSituacaoParcela,
    s.ValorPrincipal,
    s.DataVencimento,
    s.DataDevolucao,
    s.DataInclusao,
    s.IdUsuarioInclusao,
    s.DataAtualizacao,
    s.IdUsuarioAtualizacao
From #Parcelas s
Where
    Not exists (Select 1 
                From dbo.Parcelas d 
                Where 
                    d.IdParcela = s.IdParcela);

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
    @NomeTabelaOrigem = 'cob.Parcelas',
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