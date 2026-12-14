USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcBase360]    Script Date: 14/12/2026 14:48:18 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER Procedure [itau].[ProcBase360] as 

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
	Nome: ProcBase360
	Origem: misitau.misitau.dbo.Base
	Destino: itau.Base360 (+ itau.Carteiras360, itau.Produtos360)
	Estratégia: Snapshot (foto diária com histórico): insere a foto do dia, atualiza a foto do próprio dia (I/U) e marca Retirado.
				Atraso congelado = atraso da 1ª foto do mês do título.
				Sem @DataReprocessamento: a Base do mispan só tem o dia atual, não dá para refazer dias passados.
    DataCriação: 06/08/2026
    Criado por: Leonardo Matheus Talarico
    DataAtualização: 20/10/2026
    Atualizado por: João Henrique Cavalheiro Grillo

    Descrição atualização: (Data, Atualizado por, Descrição, git)

	14/08/2026 João Henrique Cavalheiro Grillo: Refatorado o processo para melhoria de performance e elegibilidade de código, agora todas as tratativas são realizadas diretamento em cross aply,
	economizando o custo da consulta ao inves de realizar diversos updates ao longo da procedure.

	26/08/2026 Leonardo Matheus Talarico: Foi modificado a forma que é inserido as infromações na temporária #Base360, pois era contado em todos os processos a quantidade total de linhas de dentro da 
	misitau.dbo.Base, mas ao contabilizar as linhas inseridas ou atualizadas na tabela física, as informações eram diferentes, já que no primeiro processo todas as linhas já haviam sido inseridas
	o que faria que só houvesse mudanças nas suas atualizações que não acompanham as linhas de origem

	04/09/2026 Leonardo Matheus Talarico e João Henrique Cavalheiro Grillo: Refatorado a forma de carregamento, onde é armazenado todos os dados em uma tabela origem, e inserido na tabela final temporaria apenas
	casos que serão atualizados ou novos inseridos.

	02/10/2026 Leonardo Matheus Talarico: Foi adicionado dentro do codigo um trecho que verificará a média da volumetria das últimas atualizações e
    também a máxima volumetria dos ultimos 3 meses diariamente. Caso a quantidade de Linhas atualizadas e inseridas na tabela final for maior que
    as atualizações recentes e também maior que 75% do que a média histórica, é lido somente 10% da tabela de destino e é recalculado a distribuição
    dos dados ao atualizar as métricas do otimizador de consultas

	20/10/2026 João Henrique Cavalheiro Grillo: Criado o campo de CategoriaContrato se baseando no campo NomeProduto de TitulosInformaçõesComplementares;
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.Base360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DataRef date = Convert(date, Getdate()),
        @DataCongelamento date = Dateadd(mm,Datediff(mm,0,Getdate()),0),
        @LinhasOrigem int = 0,
        @LinhasInseridas int = 0,
        @LinhasAtualizadas int = 0,
        @LinhasDescartadas int = 0,
        @MensagemErro varchar(max),
        @NumeroErro int,
        @LinhaErro int;


/* Sem linhas em misitau.dbo.Base (expurgo ainda não recarregado ou falha na carga): não sincroniza*/
If not exists (Select 1 From misitau.misitau.dbo.Base)
    Throw 50005, 'Nenhuma base carregada em misitau.dbo.Base', 1;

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

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criação das tabelas temporarias';

--- | Origem

If Object_id('Tempdb..#DadosOrigem') Is not null Drop table #DadosOrigem;
Create table #Origem (
	Data datetime,
	CodigoReferencia smallint,
	Carteira varchar(64),
	Produto varchar(64),
	SubProduto varchar(64),
	Cluster varchar(4),
	IdDevedor int,
	CnpjCpf varchar(14),
	IdTitulo int,
	NumeroContrato varchar(32),
	RazaoSocialNome varchar(128),
	Plano smallint,
	NumeroParcela smallint,
	DataInclusao datetime,
	DataVencimento datetime,
	DiasEmAtraso int,
	FaixaAtraso varchar(32),
	Risco money,
	SaldoVencido money,
	ValorRegularizacao money,
	FaixaValor varchar(32),
	Categoria varchar(100)
);

--- | Base360

If Object_id('Tempdb..#Base360') Is not null Drop table #Base360;
Create table #Base360 (
	Data datetime,
	CodigoReferencia smallint,
	Carteira varchar(64),
	Produto varchar(64),
	SubProduto varchar(64),
	Cluster varchar(4),
	IdDevedor int,
	CnpjCpf varchar(14),
	IdTitulo int,
	NumeroContrato varchar(32),
	RazaoSocialNome varchar(128),
	Plano smallint,
	NumeroParcela smallint,
	DataInclusao datetime,
	DataVencimento datetime,
	DiasEmAtraso int,
	FaixaAtraso varchar(32),
	Risco money,
	SaldoVencido money,
	ValorRegularizacao money,
	FaixaValor varchar(32),
	Categoria varchar(100)
);

------------------------------> Carga de tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Dados origem

Insert into #Origem (
					Data,
					CodigoReferencia,
					Carteira,
					Produto,
					SubProduto,
					Cluster,
					IdDevedor,
					CnpjCpf,
					IdTitulo,
					NumeroContrato,
					RazaoSocialNome,
					Plano,
					NumeroParcela,
					DataInclusao,
					DataVencimento,
					DiasEmAtraso,
					FaixaAtraso,
					Risco,
					SaldoVencido,
					ValorRegularizacao,
					FaixaValor,
					Categoria
				   )
Select
	@DataRef,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	IdDevedor,
	CnpjCpf,
	IdTitulo,
	NumeroContrato,
	RazaoSocialNome,
	Plano,
	NumeroParcela,
	DataInclusao,
	DataVencimento,
	DiasEmAtraso,
	FaixaAtraso,
	Risco,
	SaldoVencido,
	ValorRegularizacao,
	FaixaValor,
	NomeProduto
From misitau.misitau.dbo.Base a With(nolock)
Cross Apply (Select
				Case
					When AreaNegocio in ('02', '2', '11') then 'NCOR'
					When AreaNegocio in ('01', '1')		  then 'BPF'
				end as SubProduto,
				Datediff(day,DataVencimento, Getdate()) as DiasEmAtraso,
				Case 
					When Coalesce(ValorRegularizacao, Risco) <= 500		then '01. 0 a 500'
					When Coalesce(ValorRegularizacao, Risco) <= 1000	then '02. 501 a 1000'
					When Coalesce(ValorRegularizacao, Risco) <= 2000	then '03. 1001 a 2000'
					When Coalesce(ValorRegularizacao, Risco) <= 5000	then '04. 2001 a 5000'
					When Coalesce(ValorRegularizacao, Risco) <= 7000	then '05. 5001 a 7000'
					When Coalesce(ValorRegularizacao, Risco) <= 20000	then '06. 7001 a 20000'
					When Coalesce(ValorRegularizacao, Risco) <= 80000	then '07. 20000 a 80000'
					When Coalesce(ValorRegularizacao, Risco) > 80000	then '08. Acima de 80000'
					else '00. Sem faixa'
				end as FaixaValor
			) as CalculosA
Cross Apply (Select
				Case 
					When SubProduto = 'NCOR' then
						Case
							When DiasEmAtraso <= 90		then '01. Menor que 91'
							When DiasEmAtraso <= 180	then '02. 91 a 180'
							When DiasEmAtraso <= 360	then '03. 181 a 360'
							When DiasEmAtraso <= 720	then '04. 361 a 720'
							When DiasEmAtraso <= 1200	then '05. 721 a 1200'
							When DiasEmAtraso <= 1500	then '06. 1201 a 1500'
							When DiasEmAtraso <= 1800	then '07. 1501 a 1800'
							When DiasEmAtraso <= 2300	then '08. 1801 a 2300'
							When DiasEmAtraso > 2300	then '09. Acima de 2300'
							else '00. Sem faixa'
						end
					When SubProduto = 'BPF' then
						Case
							When DiasEmAtraso < 5		then '00. Sem faixa'
							When DiasEmAtraso <= 30		then '01. 5 a 30'
							When DiasEmAtraso <= 60		then '02. 31 a 60'
							When DiasEmAtraso <= 90		then '03. 61 a 90'
							When DiasEmAtraso <= 180	then '04. 91 a 180'
							When DiasEmAtraso <= 360	then '05. 181 a 360'
							When DiasEmAtraso <= 720	then '06. 361 a 720'
							When DiasEmAtraso <= 1200	then '07. 721 a 1200'
							When DiasEmAtraso <= 1500	then '08. 1201 a 1500'
							When DiasEmAtraso <= 1800	then '09. 1501 a 1800'
							When DiasEmAtraso <= 2300	then '10. 1801 a 2300'
							When DiasEmAtraso > 2300	then '11. Acima de 2300'
							else '00. Sem faixa'
						end
					else '00. Sem faixa'
				end as FaixaAtraso
			) as CalculosB;

--- | Base360

Insert into #Base360 (
					Data,
					CodigoReferencia,
					Carteira,
					Produto,
					SubProduto,
					Cluster,
					IdDevedor,
					CnpjCpf,
					IdTitulo,
					NumeroContrato,
					RazaoSocialNome,
					Plano,
					NumeroParcela,
					DataInclusao,
					DataVencimento,
					DiasEmAtraso,
					FaixaAtraso,
					Risco,
					SaldoVencido,
					ValorRegularizacao,
					FaixaValor,
					Categoria
				   )
Select
	Data,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	IdDevedor,
	CnpjCpf,
	IdTitulo,
	NumeroContrato,
	RazaoSocialNome,
	Plano,
	NumeroParcela,
	DataInclusao,
	DataVencimento,
	DiasEmAtraso,
	FaixaAtraso,
	Risco,
	SaldoVencido,
	ValorRegularizacao,
	FaixaValor,
	Categoria
From #Origem a With(nolock)
Where
	Not exists (Select 1
				From dbDataDwItau.itau.Base360 b With(nolock)
				Where
					a.IdDevedor = b.IdDevedor
					and a.IdTitulo = b.IdTitulo
					and Convert(date, a.Data) = Convert(date, b.Data)
					and Isnull(a.NumeroParcela,-1) = Isnull(b.NumeroParcela,-1)
					and Isnull(a.DataInclusao,'1900-01-01') = Isnull(b.DataInclusao,'1900-01-01')
					and Isnull(a.DiasEmAtraso,-1) = Isnull(b.DiasEmAtraso,-1)
					and Isnull(a.Risco,-1) = Isnull(b.Risco,-1)
					and Isnull(a.SaldoVencido,-1) = Isnull(b.SaldoVencido,-1)
					and Isnull(a.ValorRegularizacao,-1) = Isnull(b.ValorRegularizacao,-1));

Set @LinhasOrigem = @@RowCount;

------------------------------> Criação de indices

Set @Etapa = 'Criacao de indices';

/* Cria index não clusterizado */
Create unique clustered index IxOrigem on #Origem (IdDevedor, IdTitulo);

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

Insert into dbDataDwItau.itau.Base360 (
									   Data,
									   CodigoReferencia,
									   Carteira,
									   Produto,
									   SubProduto,
									   Cluster,
									   IdDevedor,
									   CnpjCpf,
									   IdTitulo,
									   NumeroContrato,
									   RazaoSocialNome,
									   Plano,
									   NumeroParcela,
									   DataInclusao,
									   DataVencimento,
									   Risco,
									   SaldoVencido,
									   ValorRegularizacao,
									   Categoria
									   )
Select
	Data,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	IdDevedor,
	CnpjCpf,
	IdTitulo,
	NumeroContrato,
	RazaoSocialNome,
	Plano,
	NumeroParcela,
	DataInclusao,
	DataVencimento,
	Risco,
	SaldoVencido,
	ValorRegularizacao,
	Categoria
From #Base360 a With(nolock)
Where
	Not exists (Select 1
				From dbDataDwItau.itau.Base360 b With(nolock)
				Where
					a.IdDevedor = b.IdDevedor
					and a.IdTitulo = b.IdTitulo
					and Convert(date, a.Data) = Convert(date, b.Data));

Set @LinhasInseridas = @@RowCount;

--- | Alterados 

Update a
Set a.Plano = b.Plano,
	a.NumeroParcela = b.NumeroParcela,
	a.DataInclusao = b.DataInclusao,
	a.DataVencimento = b.DataVencimento,
	a.DiasEmAtraso = b.DiasEmAtraso,
	a.FaixaAtraso = b.FaixaAtraso,
	a.Risco = b.Risco,
	a.SaldoVencido = b.SaldoVencido,
	a.ValorRegularizacao = b.ValorRegularizacao,
	a.FaixaValor = b.FaixaValor,
	a.Categoria = b.Categoria
From dbDataDwItau.itau.Base360 a With(nolock)
inner join #Base360 b on a.IdDevedor = b.IdDevedor
					     and a.IdTitulo = b.IdTitulo
						 and Convert(date, a.Data) = Convert(date, b.Data)
Where
	Isnull(a.NumeroParcela,'') <> Isnull(b.NumeroParcela,'')
	or Isnull(a.DataInclusao,'1900-01-01') <> Isnull(b.DataInclusao,'1900-01-01')
	or Isnull(a.DiasEmAtraso,-1) <> Isnull(b.DiasEmAtraso,-1)
	or Isnull(a.Risco,'') <> Isnull(b.Risco,'')
	or Isnull(a.SaldoVencido,'') <> Isnull(b.SaldoVencido,'')
	or Isnull(a.ValorRegularizacao,'') <> Isnull(b.ValorRegularizacao,'');

Set @LinhasAtualizadas = isnull(@@RowCount,0);

/* Marcação de contratos devolvidos/retirados */

Update a
Set a.IdRetirada = 1,
	a.DataHoraAtualizacao = Getdate()
From dbDataDwItau.itau.Base360 a With(nolock)
left join #Base360 b on a.IdDevedor = b.IdDevedor
					    and a.IdTitulo = b.IdTitulo
						and Convert(date, a.Data) = Convert(date, b.Data)
Where
	a.Data >= @DataRef
	and b.IdDevedor is null
	and a.IdRetirada is null;

Set @LinhasAtualizadas += @@Rowcount;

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
    @NomeTabelaOrigem = 'misitau.itau.Base',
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