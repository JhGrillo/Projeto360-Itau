USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcBaseMailing360]    Script Date: 14/12/2026 14:48:32 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [itau].[ProcBaseMailing360] 
	@DataReprocessamento date = null
as 

----------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
	Nome: ProcBaseMailing360
	Origem: misitau.misitau.dbo.Mailing, Carteiras + pan.Base360
	Destino: itau.BaseMailing360
	Estratégia: Incremental do dia (insere novos IdBase, atualiza IdRetirada). Devedor com vários registros no mailing
				é ativo se algum estiver ativo.
    DataCriação: 12/08/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização: 02/10/2026
    Atualizado por: Leonardo Matheus Talarico

    Descrição atualização: (Data, Atualizado por, Descrição, git)

	28/08/2026 Leonardo Matheus Talarico: Foi modificado o local onde é contabilizado o carregamento das linhas origens e a forma como é carregado a Base dentro da temporária
	#Base360, considerando apenas os IDs Bases que ainda não foram adicionados na tabela da BaseMailing360. Foi feito isso para evitar que existissem linhas carregadas de Origem,
	mas que não houvessem Linhas Inseridas e Atualizadas nas contagens.

	02/10/2026 Leonardo Matheus Talarico: Foi adicionado dentro do codigo um trecho que verificará a média da volumetria das últimas atualizações e
    também a máxima volumetria dos ultimos 3 meses diariamente. Caso a quantidade de Linhas atualizadas e inseridas na tabela final for maior que
    as atualizações recentes e também maior que 75% do que a média histórica, é lido somente 10% da tabela de destino e é recalculado a distribuição
    dos dados ao atualizar as métricas do otimizador de consultas

*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.BaseMailing360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DataRef date = Coalesce(@DataReprocessamento, Convert(date, Getdate())),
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

------------------------------> Validação do controle de carga

Set @Etapa = 'Validacao do controle de carga';

If not exists (Select 1 From etl.ControleCarga Where NomeTabela = @NomeTabela)
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

------------------------------> Validação da foto do dia

Set @Etapa = 'Validacao da foto do dia';

/* As tabelas filhas dependem do IdBase: sem a foto do dia (pan.ProcBase360) não há o que ligar */
If not exists (Select 1 From itau.Base360 Where Data = @DataRef)
    Throw 50006, 'itau.Base360 sem foto do dia: execute itau.ProcBase360 antes.', 1;

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

--- | Base

If Object_id('Tempdb..#Base') Is not null Drop table #Base;
Create table #Base (
	IdBase int primary key,
	Data datetime,
	CodigoReferencia smallint,
	IdDevedor int,
	IdTitulo int
);

--- | Mailing

If Object_id('Tempdb..#Mailing') Is not null Drop table #Mailing;
Create table #Mailing (
	IdDevedor int,
	IdCarteira int,
	CodigoReferencia smallint,
	IdRetirada int,
	Primary key (IdDevedor, CodigoReferencia)
);

--- | MailingFinal

If Object_id('Tempdb..#MailingFinal') Is not null Drop table #MailingFinal;
Create table #MailingFinal (
	IdBase int primary key,
	Data datetime,
	IdDevedor int,
	IdTitulo int,
	IdRetirada int
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Base

Insert into #Base (
					IdBase,
					Data,
					CodigoReferencia,
					IdDevedor,
					IdTitulo
				)
Select
	IdBase,
	Data,
	CodigoReferencia,
	IdDevedor,
	IdTitulo
From dbDataDwItau.itau.Base360 a With(nolock)
Where
	Data >= @DataRef
	and Not Exists (Select 1 
					From 
						dbDataDwItau.itau.BaseMailing360 b With(nolock) 
					Where 
						a.IdBase = b.IdBase
					);


--- | Mailing

Insert into #Mailing With(Tablock) (
									IdDevedor,
									IdCarteira,
									CodigoReferencia,
									IdRetirada
								   )
Select
	a.IdDevedor,
	a.IdCarteira,
	b.CodigoReferencia,
	a.IdRetirada
From misitau.misitau.dbo.Mailing a With(nolock)
Inner join misitau.misitau.dbo.Carteiras b With(nolock) on a.IdCarteira = b.IdCarteira;

--- | Mailing final

Insert into #MailingFinal (
							IdBase,
							Data,
							IdDevedor,
							IdTitulo,
							IdRetirada
						    )
Select
	b.IdBase,
	b.Data,
	a.IdDevedor,
	b.IdTitulo,
	a.IdRetirada
From #Mailing a
Inner join #Base b on a.IdDevedor = b.IdDevedor
				      and a.CodigoReferencia = b.CodigoReferencia;

Set @LinhasOrigem = @@RowCount;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Novos

Insert into dbDataDwItau.itau.BaseMailing360 (
											  IdBase,
											  Data,
											  IdDevedor,
											  IdTitulo,
											  IdRetirada
											 )
Select
	IdBase,
	Data,
	IdDevedor,
	IdTitulo,
	IdRetirada
From #MailingFinal a
Where
	Not exists (Select 1
				From dbDataDwItau.itau.BaseMailing360 b With(nolock)
				Where
					a.IdBase = b.IdBase);

Set @LinhasInseridas = @@RowCount;

--- | Alterados (mudou IdRetirada)

Update b
Set b.IdRetirada = a.IdRetirada,
    b.DataHoraAtualizacao = Getdate()
From itau.BaseMailing360 b
Inner join #MailingFinal a on a.IdBase = b.IdBase
Where
    Exists (Select a.IdRetirada 
            Except 
            Select b.IdRetirada);

Set @LinhasAtualizadas += @@RowCount;

--- | Atualiza o controle de carga na mesma transação (dado e controle andam juntos)

Update etl.ControleCarga
Set UltimaDataAtualizacao = Case 
                                when @DataRef > Isnull(Convert(date, UltimaDataAtualizacao), '19000101')
                                then Convert(datetime2(3), @DataRef)
                                else UltimaDataAtualizacao 
                            end,
    DataUltimaCarga = Getdate(),
    IdUltimaExecucao = @IdExecucao
Where
    NomeTabela = @NomeTabela;

Commit Transaction;

------------------------------> Controles de log

Set @Etapa = 'Controles de log';

/* Grava volumetria (LinhasTotaisDestino é calculado pela log.ProcControles) */
Exec log.ProcControles
    @TipoLog = 'Volumetria',
    @IdExecucao = @IdExecucao,
    @NomeTabelaOrigem = 'mispan.dbo.Mailing',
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

    /* Propaga o erro: o orquestrador precisa saber que falhou */
    Throw;

End Catch;