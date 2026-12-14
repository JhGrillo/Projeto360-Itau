USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcQuartilDia360]    Script Date: 14/12/2026 14:51:57 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [itau].[ProcQuartilDia360] 
	@DataIni date = null,   /* padrão: hoje - etl.Parametros 'DiasReprocessoResumos' */
	@DataFim date = null    /* padrão: hoje */
as 

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcQuartilDia360
    DataCriação: 20/10/2026
    Criado por: Leonardo Matheus Talarico
    DataAtualização:
    Atualizado por: 

    Descrição atualização: (Data, Atualizado por, Descrição, git)
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.QuartilDia360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DiasReprocesso int,
        @LinhasOrigem int = 0,
        @LinhasInseridas int = 0,
        @LinhasAtualizadas int = 0,
        @MensagemErro varchar(max),
        @NumeroErro int,
        @LinhaErro int;

/* Janela: [@DataIni, @DataFim]. Padrão: últimos N dias (etl.Parametros 'DiasReprocessoResumos') até hoje */
Select
    @DiasReprocesso = Try_convert(int, Valor)
From etl.Parametros
Where
    NomeParametro = 'DiasReprocessoResumos';

Set @DataIni = Dateadd(month, Datediff(month, 0, Getdate()),0);
Set @DataFim = Dateadd(day, Datediff(day, 0, Getdate()),0);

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

If @DataIni > @DataFim
    Throw 50030, 'Janela inválida: @DataIni maior que @DataFim.', 1;

/* O Quartil nasce da Base do mês: sem o último dia dela não há o que resumir */
If not exists (Select 1 From itau.Base360 Where Data = @DataFim)
    Throw 50007, 'itau.Base360 sem dados do dia: execute itau.Base360 antes.', 1;

--------------------------------> Limpeza de tabela

Set @Etapa = 'Limpeza de tabela';

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criação das tabelas temporarias';

--- | Quartil Dia 360

Drop table if exists #QuartilDia360;
Create Table #QuartilDia360 (
	Data datetime,
	CodigoReferencia int,
	Carteira varchar(64),
	DiaUtil int,
	SubProduto varchar(64),
	Cluster varchar(32),
	Referencia varchar(64),
	Nome varchar(150),
	Coordenador varchar(64),
	Supervisor varchar(64),
	ValorCaixa money,
	ValorRegularizacao money,
	MetaCaixa money,
	MetaRegularizacao money,
	ICMCaixa float,
	ICMRegularizacao float,
	ValorCaixaProjetado money,
	ValorRegularizacaoProjetado money,
	IcmProjetadoCaixa float,
	IcmProjetadoRegularizacao float,
	Quartil int
);

------------------------------> Carga de tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Quartil Dia 360

/* Calendario */

With CalendarioCTE as (
Select 
	Data,
	Mes,
	Ano,
	DiaUtil,
	Feriado
From
	[srv-dbbi].Dw.geral.Calendario With(nolock)
Where
	Year(Data) = Year(@DataIni)
	and Month(Data) = Month(@DataIni)
),

/* Agregação de Pagamentos */
PagamentosCTE as(
	Select distinct
		IdBase,
		Data as DataPagamento,
		ValorPago,
		Referencia
	From dbDataDwItau.itau.Pagamentos360 With(nolock)
	Where
		Data Between @DataIni and @DataFim
),

/* Agregação de Base */
BaseCTE as (
	Select distinct
		IdBase,
		Data,
		CodigoReferencia,
		Carteira,
		SubProduto,
		Case When Cluster like 'W%' then 'WO' else 'Ativo' end as Cluster,
		ValorRegularizacao
	From dbDataDwItau.itau.Base360 With(nolock)
	Where 
		Data Between @DataIni and @DataFim
),

/* Agregação de Capacity */
CapacityCTE as (
	Select distinct
		CD_USR as Referencia,
		Max(Convert(int, Right(Ref, 2))) as Mes,
		dbDataDwItau.dbo.fnFormatarTexto(Coringa_2) as Equipe,
		Case When Coringa_3 like 'PURC%' Then 'Purc' Else Coringa_3 End as Carteira,
		Case When Coringa_3 like 'PURC%' Then Replace(Coringa_3, 'Purc', '') Else Coringa_3 End as SubProduto,
		dbDataDwItau.dbo.fnFormatarTexto(Nm_fun) as Nome,
		NM_CRD as Coordenador,
		NM_SPV as Supervisor
	From [srv-dbbi].[dbdatadwitau].[itau].[ControleCapacityHistorico] a With(nolock)
	Where
		Dc_Sit not in ('Desligado')
	Group by
		dbDataDwItau.dbo.fnFormatarTexto(Coringa_2),
		Coringa_3,
		CD_USR,
		Nm_fun,
		NM_CRD,
		NM_SPV
),

/* Agregação de Usuarios */
UsuariosCTE as (
	Select Distinct
		Max(a.Mes) as Mes,
		b.Referencia,
		dbDataDwItau.dbo.fnFormatarTexto(b.Nome) as Nome,
		Case When Equipe like 'WO%' then 'WO' else Equipe end as Equipe,
		a.Carteira,
		a.Subproduto,
		a.Coordenador,
		a.Supervisor
	From CapacityCTE a With(nolock)
	Inner join misitau.misitau.dbo.Usuarios b With(nolock) on a.Referencia = b.Referencia							
	Where
		Mes >= (Select Max(Mes) From CapacityCTE)
	Group by
		b.Referencia,
		b.Nome,
		a.Equipe,
		a.Carteira,
		a.Subproduto,
		a.Coordenador,
		a.Supervisor
),

/* Agregação de Metas */
MetasCTE as (
	Select
		Mes,
		dbDataDwItau.dbo.fnFormatarTexto(Equipe) as Equipe,
		SubProduto,
		MetaCaixa,
		MetaRegularizacao,
		Segmento
	From (
		Select
			Convert(int, Right(Ref, 2)) as Mes,
			Equipe,
			Case when Carteira like 'Purc%' then Replace(Carteira, 'Purc', '') else Carteira end as SubProduto,
			Case When Tipo = 'MetaCaixa' then Meta_1 End as MetaCaixa,
			Case When Tipo = 'MetaRegularização' then Meta_1 End as MetaRegularizacao,
			Segmento
		From
			[srv-dbbi].[dbDataDwItau].[Itau].[MetasQuartil] With(nolock)
	
		Union all 

		Select
			Convert(int, Right(Ref, 2)) as Mes,
			Equipe,
			Case when Carteira like 'Purc%' then Replace(Carteira, 'Purc', '') else Carteira end as SubProduto,
			Case When Tipo = 'MetaCaixa' then Meta_1 End as MetaCaixa,
			Case When Tipo = 'MetaRegularização' then Meta_1 End as MetaRegularizacao,
			Segmento
		From
			dbDataDwItau.Itau.MetasQuartil With(nolock)
	) a
),

/* Agregação de Metas por usuarios */
ConsolidaMetasCTE as (
	Select Distinct
		a.Referencia,
		a.Nome,
		a.Equipe,
		a.Carteira,
		a.SubProduto,
		a.Coordenador,
		a.Supervisor,
		b.MetaCaixa,
		b.MetaRegularizacao	
	From UsuariosCTE a
	inner join (Select Distinct
					Mes,
					dbDataDwItau.dbo.fnFormatarTexto(Equipe) as Equipe,
					SubProduto,
					Case when Segmento = 'Hibrida' or (Segmento = 'Geral' and Equipe like 'wo%') then Sum(MetaCaixa) End as MetaCaixa,
					Case when Segmento = 'Hibrida' then Sum(MetaRegularizacao) end as MetaRegularizacao
				From
					MetasCTE
				Where 
					Mes >= (Select Max(Mes) From MetasCTE)
				Group by
					Mes,
					Equipe,
					SubProduto,
					Segmento) b on a.Equipe = b.Equipe
								and a.SubProduto = b.Subproduto
	Where
		b.Mes = (Select Max(Mes) From MetasCTE)
),

/* Agregação de Meta e Pagamentos */
MetaPagamentosCTE as (
	Select Distinct
		a.DataPagamento as Data,
		b.CodigoReferencia,
		b.Carteira, 
		c.SubProduto,
		Case when c.Equipe like 'WO%' then 'WO' else b.Cluster End as Cluster,
		c.Referencia,
		c.Nome,
		c.Coordenador,
		c.Supervisor,
		Sum(a.ValorPago) as ValorCaixa,
		Sum(b.ValorRegularizacao) as ValorRegularizacao,
		c.MetaCaixa,
		Case When b.Cluster = 'WO' then '' else c.MetaRegularizacao end as MetaRegularizacao
	From PagamentosCTE a
	Left join BaseCTE b on a.IdBase = b.IdBase
	Left join ConsolidaMetasCTE c on a.Referencia = c.Referencia
	Group by
		a.DataPagamento,
		b.CodigoReferencia,
		b.Carteira, 
		c.SubProduto,
		c.Equipe,
		b.Cluster,
		c.Referencia,
		c.Nome,
		c.Coordenador,
		c.Supervisor,
		c.MetaCaixa,
		c.MetaRegularizacao
),
/* Grava o maximo de dias uteis do mes */
DiasUteisMes as (
	Select 
		Mes, 
		Max(DiaUtil) as DiaUtil 
	From CalendarioCTE 
	Group by 
		Mes
),

/* Calculo de Icm */
IcmCTE as (
	Select 
		Year(a.Data) as Ano,
		Month(a.Data) as Mes,
		CodigoReferencia,
		Carteira,
		b.DiaUtil,
		c.DiaUtil as DiasUteisMes,
		SubProduto,
		Cluster,
		Referencia,
		Nome,
		Coordenador,
		Supervisor,
		ValorCaixa,
		ValorRegularizacao,
		Nullif(MetaCaixa, 0) as MetaCaixa,
		Nullif(MetaRegularizacao, 0) as MetaRegularizacao,
		ValorCaixa / NULLIF(MetaCaixa, 0) as ICMCaixa,
		Nullif(ValorRegularizacao / NULLIF(MetaRegularizacao, 0), 0) as ICMRegularizacao
	From MetaPagamentosCTE a
	inner join CalendarioCTE b on a.Data = b.Data
	inner join DiasUteisMes c on Month(a.Data) = c.Mes
)

-- | Quartil Dia 360
Insert into #QuartilDia360 (
							Data,
							CodigoReferencia,
							Carteira,
							DiaUtil,
							SubProduto,
							Cluster,
							Referencia,
							Nome,
							Coordenador,
							Supervisor,
							ValorCaixa,
							ValorRegularizacao,
							MetaCaixa,
							MetaRegularizacao,
							ICMCaixa,
							ICMRegularizacao,
							ValorCaixaProjetado,
							ValorRegularizacaoProjetado,
							IcmProjetadoCaixa,
							IcmProjetadoRegularizacao,
							Quartil
							)
Select Distinct
	@DataFim as Data,
	CodigoReferencia,
	Carteira,
	DiaUtil,
	SubProduto,
	Cluster,
	Referencia,
	Nome,
	Coordenador,
	Supervisor,
	Sum(ValorCaixa) as ValorCaixa,
	Sum(ValorRegularizacao) as ValorRegularizacao,
	Sum(distinct MetaCaixa) as MetaCaixa,
	Sum(distinct MetaRegularizacao) as MetaRegularizacao,
	Sum(ICMCaixa) as ICMCaixa,
	Sum(ICMRegularizacao) as ICMRegularizacao,
	((Sum(ValorCaixa) / DiaUtil) *  DiasUteisMes) as ValorCaixaProjetado,
	Case When Cluster = 'WO' then cast(null as money) else ((Sum(ValorRegularizacao) / DiaUtil) * DiasUteisMes) end as ValorRegularizacaoProjetado,
	((Sum(ValorCaixa) / DiaUtil) * DiasUteisMes) / MetaCaixa as IcmProjetadoCaixa,
	((Sum(ValorRegularizacao) / DiaUtil) * DiasUteisMes) / MetaRegularizacao as IcmProjetadoRegularizacao,
	Case 
		When Cluster = 'WO' then ntile(4) OVER (PARTITION BY CodigoReferencia, Carteira, SubProduto, Cluster ORDER BY ICMCaixa DESC)
		Else ntile(4) OVER (PARTITION BY CodigoReferencia, Carteira, SubProduto, Cluster ORDER BY ((ICMCaixa + IcmRegularizacao) / 2) DESC) 
	End as Quartil
From IcmCTE		
Where
	Nome is not null
Group by
	CodigoReferencia,
	Carteira,
	DiaUtil,
	SubProduto,
	Cluster,
	Referencia,
	Nome,
	Coordenador,
	Supervisor,
	DiasUteisMes,
	MetaCaixa,
	MetaRegularizacao,
	IcmCaixa,
	IcmRegularizacao;

Set @LinhasOrigem = @@RowCount;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Substitui os dias da janela

Delete a
From itau.QuartilDia360 a
Where
    Year(Data) = Year(@DataIni) 
	and Month(Data) >= Month(@DataIni);

--- | Tabela fisica

Insert into dbDataDwItau.itau.QuartilDia360 (
											 Data,
											 CodigoReferencia,
											 Carteira,
											 DiaUtil,
											 SubProduto,
											 Cluster,
											 Referencia,
											 Nome,
											 Coordenador,
											 Supervisor,
											 ValorCaixa,
											 ValorRegularizacao,
											 MetaCaixa,
											 MetaRegularizacao,
											 ICMCaixa,
											 ICMRegularizacao,
											 ValorCaixaProjetado,
											 ValorRegularizacaoProjetado,
											 IcmProjetadoCaixa,
											 IcmProjetadoRegularizacao,
											 Quartil
											 )
Select
	Data,
	CodigoReferencia,
	Carteira,
	DiaUtil,
	SubProduto,
	Cluster,
	Referencia,
	Nome,
	Coordenador,
	Supervisor,
	ValorCaixa,
	ValorRegularizacao,
	MetaCaixa,
	MetaRegularizacao,
	ICMCaixa,
	ICMRegularizacao,
	ValorCaixaProjetado,
	ValorRegularizacaoProjetado,
	IcmProjetadoCaixa,
	IcmProjetadoRegularizacao,
	Quartil
From
	#QuartilDia360;

Set @LinhasInseridas = @@Rowcount;

--- | Atualiza o controle de carga na mesma transação (dado e controle andam juntos)

Update etl.ControleCarga
Set UltimaDataAtualizacao = Case
                                when @DataFim > Isnull(Convert(date, UltimaDataAtualizacao), '19000101')
                                then Convert(datetime2(3), @DataFim)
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
    @NomeTabelaOrigem = 'itau.Base360',
    @NomeTabelaDestino = @NomeTabela,
    @LinhasOrigem = @LinhasOrigem,
    @LinhasInseridas = @LinhasInseridas,
    @LinhasAtualizadas = @LinhasAtualizadas;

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