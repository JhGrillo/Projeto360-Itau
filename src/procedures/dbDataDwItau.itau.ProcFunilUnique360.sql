USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcFunilUnique360]    Script Date: 14/12/2026 14:50:55 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER Procedure [itau].[ProcFunilUnique360] 
	@DataIni date = null,   /* padrão: hoje - etl.Parametros 'DiasReprocessoResumos' (o mês inteiro é recalculado) */
	@DataFim date = null    /* padrão: hoje */
as 

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
	Nome: ProcFunilUnique360
	Origem: itau.FaixaAtrasos360, itau.FaixaValores360, itau.FaixaPlanoPagos360, dw.geral.Calendario (dia útil)
	Destino: itau.FunilUnique360
	Estratégia: Janela. Recalcula o(s) mês(es) da janela inteiros, do dia 1 até @DataFim (Delete + Insert na mesma transação).
				Mês inteiro porque a faixa do contrato no mês (a maior) pode mudar com dias novos.
				Retenção: etl.TabelasExpurgo (4 meses).
	Regras: Contrato = IdDevedor + IdTitulo. Em cada dia, quantos contratos já tiveram a etapa desde o dia 1 do mês.
			Mailing: contrato conta desde o primeiro dia em que esteve no mailing ou foi trabalhado.
			Faixas do contrato no mês = maior faixa do mês, na ordem das tabelas de faixas (faixa fora delas fica por último).
			SaldoVencido = maior SaldoVencido do contrato no mês, a partir da entrada (e do dia de cada evento).  [VALIDAR]
			Valores de acordo/vencimento/pagamento = acumulado dos valores diários.
    DataCriação: 27/08/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização: 08/10/2026
    Atualizado por: João Henrique Cavalheiro Grillo

    Descrição atualização: (Data, Atualizado por, Descrição, git)
	08/10/2026 João Henrique Cavalheiro Grillo:
	- Campos adicionados, valores de base (Regularizacao e SaldoVencido), valores de acordos, vencimentos e pagamentos (Valor e Regularização).
*/

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.FunilUnique360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DiasReprocesso int,
        @MesIni date,
        @MenorDataAnalitico date,
        @Mensagem nvarchar(2048),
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

Set @DataFim = Isnull(@DataFim, Convert(date, Getdate()));
Set @DataIni = Isnull(@DataIni, Dateadd(day, -Isnull(@DiasReprocesso, 3), @DataFim));
Set @MesIni = Datefromparts(Year(@DataIni), Month(@DataIni), 1);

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

If not exists (Select 1 From itau.DevedoresDia360 Where Data = @DataFim)
    Throw 50007, 'itau.DevedoresDia360 sem dados do dia: execute itau.DevedoresDia360 antes.', 1;

/* O mês precisa estar inteiro na analítica. Só é erro se a Base360 tem dias do mês que a analítica não tem
   (ex.: analítica começou a rodar no meio do mês). Ambiente novo, sem Base360 antes, segue normalmente. */
Select
    @MenorDataAnalitico = Min(Data)
From itau.DevedoresDia360;

If @MenorDataAnalitico > @MesIni
   and exists (Select 1 From itau.Base360 Where Data >= @MesIni and Data < @MenorDataAnalitico)
Begin
    Set @Mensagem = N'ProcFunilUnique360: o mês de ' + Convert(nvarchar(10), @MesIni, 103)
                  + N' não está inteiro na itau.DevedoresDia360 (começa em ' + Convert(nvarchar(10), @MenorDataAnalitico, 103)
                  + N'). Execute itau.ProcDevedoresDia360 com @DataIni = o dia 1 do mês antes.';
    Throw 50011, @Mensagem, 1;
End;

--------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

Drop table if exists #Dias;
Create table #Dias (
    Data date not null primary key,
    MesInicio date not null,
    DiaUtil int null
);

Drop table if exists #RankFaixa;
Create table #RankFaixa (
    Tipo char(2) not null,      /* FA = atraso (e congelada), FV = valor, FP = plano pago */
    Faixa varchar(32) not null,
    Ordem int not null,
    Primary key (Tipo, Faixa)
);

Drop table if exists #DiaDevedor;
Create table #DiaDevedor (
    MesInicio date not null,
    Data date not null,
    IdDevedor int not null,
    CodigoReferencia smallint not null,
    Carteira varchar(64),
	Produto varchar(64),
	Subproduto varchar(16),
	Cluster char(2),
    FaixaAtraso varchar(32),
    FaixaValor varchar(32),
    OrdemAtraso int,
    OrdemValor int,
	SaldoVencido money,
	ValorRegularizacao money,
    ValorSaldoVencido money,
    Entrada smallint,
    Mailing smallint,
    Trabalhado smallint,
    Atendimento smallint,
    CPC smallint,
    Acordo smallint,
    AcordoDireto smallint,
    AcordoIndireto smallint,
    Vencimento smallint,
    Pagamento smallint
);

Drop table if exists #DevedorMes;
Create table #DevedorMes (
    IdSegmento int null,
    MesInicio date not null,
    IdDevedor int not null,
    CodigoReferencia smallint not null,
    Carteira varchar(64),
	Produto varchar(64),
	SubProduto varchar(64),
	Cluster char(2),
    FaixaAtraso varchar(32),
    FaixaValor varchar(32),
    ValorSaldoVencido money,
	ValorRegularizacao money,
    DtBase date,
    DtEntrada date,
    DtMailing date,
    DtTrabalhado date,
    DtAtendimento date,
    DtCPC date,
    DtAcordo date,
    DtAcordoDireto date,
    DtAcordoIndireto date,
    DtVencimento date,
    DtPagamento date
);

Drop table if exists #Segmento;
Create table #Segmento (
    IdSegmento int not null primary key,
    MesInicio date not null,
    CodigoReferencia smallint not null,
    Carteira varchar(64),
	Produto varchar(64),
	SubProduto varchar(16),
	Cluster char(2),
    FaixaAtraso varchar(32),
    FaixaValor varchar(32)
);

Drop table if exists #Incremento;
Create table #Incremento (
    IdSegmento int not null,
    Data date not null,
    Medida varchar(40) not null,
    Valor money null
);

Drop table if exists #Diario;
Create table #Diario (
    IdSegmento int not null,
    Data date not null,
    Base money,
    Entrada money,
    ValorSaldoVencido money,
	ValorRegularizacao money,
    Mailing money,
    Trabalhado money,
    Atendimento money,
    CPC money,
    Acordo money,
    AcordoDireto money,
    AcordoIndireto money,
    ValorAcordo money,
    ValorAcordoSaldoVencido money,
	ValorAcordoRegularizacao money,
    Vencimento money,
    ValorVencimento money,
    ValorVencimentoSaldoVencido money,
	ValorVencimentoRegularizacao money,
    Pagamento money,
    ValorPagamento money,
    ValorPagamentoSaldoVencido money,
	ValorPagamentoRegularizacao money,
    Primary key (IdSegmento, Data)
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

With Dias as (
    Select @MesIni as Data
    Union all
    Select
        Dateadd(day, 1, Data)
    From Dias
    Where
        Data < @DataFim
)
Insert into #Dias (
                    Data,
                    MesInicio
                  )
Select
    Data,
    Datefromparts(Year(Data), Month(Data), 1)
From Dias
Option (Maxrecursion 400);

/* DiaUtil é nulo em fim de semana e feriado */
Update d
Set d.DiaUtil = c.DiaUtil
From #Dias d
Inner join [srv-dbbi].Dw.geral.Calendario c With(nolock) on c.Data = d.Data;

------------------------------> Carga da ordem das faixas

Set @Etapa = 'Carga da ordem das faixas';

Insert into #RankFaixa (
                        Tipo,
                        Faixa,
                        Ordem
                    )
Select
    'FA',
    FaixaAtraso,
    Max(Ordem)
From (Select
          FaixaAtraso,
          Dense_rank() Over (Order by DiasAte) as Ordem
      From itau.FaixaAtrasos360
      Where
          FaixaAtraso is not null) a
Group by
    FaixaAtraso
Union all
Select
    'FV',
    FaixaValor,
    Max(Ordem)
From (Select
          FaixaValor,
          Dense_rank() Over (Order by ValorAte) as Ordem
      From itau.FaixaValores360
      Where
          FaixaValor is not null) a
Group by
    FaixaValor

------------------------------> Carga dos dias do mês por contrato

Set @Etapa = 'Carga dos dias do mes por contrato';

Insert into #DiaDevedor (
						 MesInicio,
						 Data,
						 IdDevedor,
						 CodigoReferencia,
						 Carteira,
						 Produto,
						 Subproduto,
						 Cluster,
						 FaixaAtraso,
						 FaixaValor,
						 OrdemAtraso,
						 OrdemValor,
						 SaldoVencido,
						 ValorRegularizacao,
						 Entrada,
						 Mailing,
						 Trabalhado,
						 Atendimento,
						 CPC,
						 Acordo,
						 AcordoDireto,
						 AcordoIndireto,
						 Vencimento,
						 Pagamento
                        )
Select
    Datefromparts(Year(x.Data), Month(x.Data), 1),
    x.Data,
    x.IdDevedor,
    x.CodigoReferencia,
    x.Carteira,
	x.Produto,
	x.Subproduto,
	x.Cluster,
    x.FaixaAtraso,
    x.FaixaValor,
    Isnull(fa.Ordem, 0),
    Isnull(fv.Ordem, 0),
    x.SaldoVencido,
	x.ValorRegularizacao,
    x.Entrada,
    x.Mailing,
    x.Trabalhado,
    x.Atendimento,
    x.CPC,
    x.Acordo,
    x.AcordoDireto,
    x.AcordoIndireto,
    x.Vencimento,
    x.Pagamento
From itau.DevedoresDia360 x
Left join #RankFaixa fa on fa.Tipo = 'FA' and fa.Faixa = x.FaixaAtraso
Left join #RankFaixa fv on fv.Tipo = 'FV' and fv.Faixa = x.FaixaValor
Where
    x.Data >= @MesIni
    and x.Data <= @DataFim;

Set @LinhasOrigem = @@Rowcount;

Create clustered index IxDiaContrato on #DiaDevedor (MesInicio, IdDevedor, CodigoReferencia, Data);

------------------------------> Contrato no mês: primeira data de cada etapa e maior faixa

Set @Etapa = 'Contrato no mes';

Insert into #DevedorMes (
                         MesInicio,
						 IdDevedor,
						 CodigoReferencia,
						 Carteira,
						 Produto,
						 SubProduto,
						 Cluster,
						 FaixaAtraso,
						 FaixaValor,
						 ValorSaldoVencido,
						 ValorRegularizacao,
						 DtBase,
						 DtEntrada,
						 DtMailing,
						 DtTrabalhado,
						 DtAtendimento,
						 DtCPC,
						 DtAcordo,
						 DtAcordoDireto,
						 DtAcordoIndireto,
						 DtVencimento,
						 DtPagamento
                        )
Select Distinct
	g.MesInicio,
	g.IdDevedor,
	g.CodigoReferencia,
	g.Carteira,
	g.Produto,
	g.SubProduto,
	g.Cluster,
	fa.FaixaAtraso,
	fv.FaixaValor,
	g.ValorSaldoVencido,
	g.ValorRegularizacao,
	g.DtBase,
	g.DtEntrada,
	g.DtMailing,
	g.DtTrabalhado,
	g.DtAtendimento,
	g.DtCPC,
	g.DtAcordo,
	g.DtAcordoDireto,
	g.DtAcordoIndireto,
	g.DtVencimento,
	g.DtPagamento
From (Select
          MesInicio,
          IdDevedor,
          CodigoReferencia,
          Max(Carteira) as Carteira,
		  Max(Produto) as Produto,
		  Max(SubProduto) as SubProduto,
		  Max(Cluster) as Cluster,
          Max(ValorSaldoVencido) as ValorSaldoVencido,
		  Max(ValorRegularizacao) as ValorRegularizacao,
          Min(Data) as DtBase,
          Min(Case when Entrada > 0 then Data end) as DtEntrada,
          Min(Case when Mailing > 0 or Trabalhado > 0 then Data end) as DtMailing,
          Min(Case when Trabalhado > 0 then Data end) as DtTrabalhado,
          Min(Case when Atendimento > 0 then Data end) as DtAtendimento,
          Min(Case when CPC > 0 then Data end) as DtCPC,
          Min(Case when Acordo > 0 then Data end) as DtAcordo,
          Min(Case when AcordoDireto > 0 then Data end) as DtAcordoDireto,
          Min(Case when AcordoIndireto > 0 then Data end) as DtAcordoIndireto,
          Min(Case when Vencimento > 0 then Data end) as DtVencimento,
          Min(Case when Pagamento > 0 then Data end) as DtPagamento
      From #DiaDevedor
      Group by
          MesInicio,
          IdDevedor,
          CodigoReferencia) g
Outer apply (Select top 1
                 FaixaAtraso
             From #DiaDevedor d
             Where
                 d.MesInicio = g.MesInicio
                 and d.IdDevedor = g.IdDevedor
                 and d.CodigoReferencia = g.CodigoReferencia
             Order by
                 d.OrdemAtraso desc,
                 d.Data desc) fa
Outer apply (Select top 1
                 FaixaValor
             From #DiaDevedor d
             Where
                 d.MesInicio = g.MesInicio
                 and d.IdDevedor = g.IdDevedor
                 and d.CodigoReferencia = g.CodigoReferencia
             Order by
                 d.OrdemValor desc,
                 d.Data desc) fv;

Create clustered index IxContratoMes on #DevedorMes (MesInicio, IdDevedor, CodigoReferencia);

/* Segmento = mês + carteira + faixas do mês */
With Numeracao as (
    Select
        IdSegmento,
        Dense_rank() Over (Order by MesInicio, CodigoReferencia, Carteira, Produto, SubProduto, Cluster, FaixaAtraso, FaixaValor) as Numero
    From #DevedorMes
)
Update Numeracao
Set IdSegmento = Numero;

Insert into #Segmento (
                        IdSegmento,
                        MesInicio,
                        CodigoReferencia,
                        Carteira,
						Produto,
						SubProduto,
						Cluster,
                        FaixaAtraso,
                        FaixaValor
                       )
Select distinct
    IdSegmento,
    MesInicio,
    CodigoReferencia,
    Carteira,
	Produto,
	SubProduto,
	Cluster,
    FaixaAtraso,
    FaixaValor
From #DevedorMes;

------------------------------> Incrementos por dia

Set @Etapa = 'Incrementos por dia';

--- | Contagens únicas e saldo vencido: entram no dia da primeira ocorrência

Insert into #Incremento (
                            IdSegmento,
                            Data,
                            Medida,
                            Valor
                        )
Select
    m.IdSegmento,
    v.Data,
    v.Medida,
    v.Valor
From #DevedorMes m
Cross apply (Values
                    ('Base', m.DtBase, 1),
                    ('Entrada', m.DtEntrada, 1),
                    ('ValorSaldoVencido', m.DtBase, m.ValorSaldoVencido),
					('ValorRegularizacao', m.DtBase, m.ValorRegularizacao),
                    ('Mailing', m.DtMailing, 1),
                    ('Trabalhado', m.DtTrabalhado, 1),
                    ('Atendimento', m.DtAtendimento, 1),
                    ('CPC', m.DtCPC, 1),
                    ('Acordo', m.DtAcordo, 1),
                    ('AcordoDireto', m.DtAcordoDireto, 1),
                    ('AcordoIndireto', m.DtAcordoIndireto, 1),
                    ('Vencimento', m.DtVencimento, 1),
                    ('Pagamento', m.DtPagamento, 1),
                    ('ValorAcordoSaldoVencido', m.DtAcordo, m.ValorSaldoVencido),
					('ValorAcordoRegularizacao', m.DtAcordo, m.ValorRegularizacao),
                    ('ValorVencimentoSaldoVencido', m.DtVencimento, m.ValorSaldoVencido),
					('ValorVencimentoRegularizacao', m.DtVencimento, m.ValorRegularizacao),
                    ('ValorPagamentoSaldoVencido', m.DtPagamento, m.ValorSaldoVencido),
					('ValorPagamentosRegularizacao', m.DtPagamento, m.ValorRegularizacao)
            ) v (Medida, Data, Valor)
Where
    v.Data is not null;

--- | Valores: entram no dia em que aconteceram (acumulado dos valores diários)

Insert into #Incremento (
                            IdSegmento,
                            Data,
                            Medida,
                            Valor
                        )
Select
    m.IdSegmento,
    x.Data,
    v.Medida,
    v.Valor
From itau.DevedoresDia360 x
Inner join #DevedorMes m on m.MesInicio = Datefromparts(Year(x.Data), Month(x.Data), 1)
                             and m.IdDevedor = x.IdDevedor
                             and m.CodigoReferencia = x.CodigoReferencia
Cross apply (Values
                    ('ValorAcordo', x.ValorAcordo),
                    ('ValorVencimento', x.ValorVencimento),
                    ('ValorPagamento', x.ValorPagamento)
            ) v (Medida, Valor)
Where
    x.Data >= @MesIni
    and x.Data <= @DataFim
    and v.Valor is not null;

Insert into #Diario (
                    IdSegmento,
                    Data,
                    Base,
                    Entrada,
                    ValorSaldoVencido,
					ValorRegularizacao,
                    Mailing,
                    Trabalhado,
                    Atendimento,
                    CPC,
                    Acordo,
                    AcordoDireto,
                    AcordoIndireto,
                    ValorAcordo,
                    ValorAcordoSaldoVencido,
					ValorAcordoRegularizacao,
                    Vencimento,
                    ValorVencimento,
                    ValorVencimentoSaldoVencido,
					ValorVencimentoRegularizacao,
                    Pagamento,
                    ValorPagamento,
                    ValorPagamentoSaldoVencido,
					ValorPagamentoRegularizacao
                )
Select
    IdSegmento,
    Data,
    Sum(Case when Medida = 'Base' then Valor end),
    Sum(Case when Medida = 'Entrada' then Valor end),
    Sum(Case when Medida = 'ValorSaldoVencido' then Valor end),
	Sum(Case When Medida = 'ValorRegularizacao' then Valor end),
    Sum(Case when Medida = 'Mailing' then Valor end),
    Sum(Case when Medida = 'Trabalhado' then Valor end),
    Sum(Case when Medida = 'Atendimento' then Valor end),
    Sum(Case when Medida = 'CPC' then Valor end),
    Sum(Case when Medida = 'Acordo' then Valor end),
    Sum(Case when Medida = 'AcordoDireto' then Valor end),
    Sum(Case when Medida = 'AcordoIndireto' then Valor end),
    Sum(Case when Medida = 'ValorAcordo' then Valor end),
    Sum(Case when Medida = 'ValorAcordoSaldoVencido' then Valor end),
	Sum(Case when Medida = 'ValorAcordoRegularizacao' then Valor end),
    Sum(Case when Medida = 'Vencimento' then Valor end),
    Sum(Case when Medida = 'ValorVencimento' then Valor end),
    Sum(Case when Medida = 'ValorVencimentoSaldoVencido' then Valor end),
	Sum(Case when Medida = 'ValorVencimentoRegularizacao' then Valor end),
    Sum(Case when Medida = 'Pagamento' then Valor end),
    Sum(Case when Medida = 'ValorPagamento' then Valor end),
    Sum(Case when Medida = 'ValorPagamentoSaldoVencido' then Valor end),
	Sum(Case when Medida = 'ValorPagamentoRegularizacao' then Valor end)
From #Incremento
Group by
    IdSegmento,
    Data;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Substitui o(s) mês(es) da janela, do dia 1 até @DataFim

Delete a
From itau.FunilUnique360 a
Where
    a.Data >= @MesIni
    and a.Data <= @DataFim;

--- | Soma acumulada no mês (1 linha por dia x segmento, a partir do primeiro contrato do segmento)

Insert into itau.FunilUnique360 (
                                Ano,
								Mes,
								Data,
								DiaUtil,
								CodigoReferencia,
								Carteira,
								Produto,
								SubProduto,
								Cluster,
								FaixaAtraso,
								FaixaValor,
								Base,
								Mailing,
								Trabalhado,
								Atendido,
								CPC,
								Acordo,
								Vencimento,
								Pagamento,
								ValorRegularizacao,
								ValorSaldoVencido,
								ValorAcordo,
								ValorAcordoRegularizacao,
								ValorVencimento,
								ValorVencimentoRegularizacao,
								ValorPagamento,
								ValorPagamentoRegularizacao
                            )
Select
    Year(a.Data),
    Month(a.Data),
    Data,
	DiaUtil,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	FaixaAtraso,
	FaixaValor,
	Base,
	Mailing,
	Trabalhado,
	Atendido,
	CPC,
	Acordo,
	Vencimento,
	Pagamento,
	ValorRegularizacao,
	ValorSaldoVencido,
	ValorAcordo,
	ValorAcordoRegularizacao,
	ValorVencimento,
	ValorVencimentoRegularizacao,
	ValorPagamento,
	ValorPagamentoRegularizacao
From (Select
      c.Data,
      c.DiaUtil,
      s.CodigoReferencia,
      s.Carteira,
	  s.Produto,
	  s.SubProduto,
	  s.Cluster,
      s.FaixaAtraso,
      s.FaixaValor,
      Convert(int, Sum(Isnull(d.Base, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding)) as Base,
      Convert(int, Sum(Isnull(d.Entrada, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding)) as Entrada,
      Sum(Isnull(d.ValorSaldoVencido, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding) as ValorSaldoVencido,
	  Sum(Isnull(d.ValorRegularizacao, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding) as ValorRegularizacao,
      Convert(int, Sum(Isnull(d.Mailing, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding)) as Mailing,
      Convert(int, Sum(Isnull(d.Trabalhado, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding)) as Trabalhado,
      Convert(int, Sum(Isnull(d.Atendimento, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding)) as Atendido,
      Convert(int, Sum(Isnull(d.CPC, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding)) as CPC,
      Convert(int, Sum(Isnull(d.Acordo, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding)) as Acordo,
      Convert(int, Sum(Isnull(d.AcordoDireto, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding)) as AcordoDireto,
      Convert(int, Sum(Isnull(d.AcordoIndireto, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding)) as AcordoIndireto,
      Sum(Isnull(d.ValorAcordo, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding) as ValorAcordo,
      Sum(Isnull(d.ValorAcordoSaldoVencido, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding) as ValorAcordoSaldoVencido,
	  Sum(Isnull(d.ValorAcordoRegularizacao, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding) as ValorAcordoRegularizacao,
      Convert(int, Sum(Isnull(d.Vencimento, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding)) as Vencimento,
      Sum(Isnull(d.ValorVencimento, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding) as ValorVencimento,
      Sum(Isnull(d.ValorVencimentoSaldoVencido, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding) as ValorVencimentoSaldoVencido,
	  Sum(Isnull(d.ValorVencimentoRegularizacao, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding) as ValorVencimentoRegularizacao,
      Convert(int, Sum(Isnull(d.Pagamento, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding)) as Pagamento,
      Sum(Isnull(d.ValorPagamento, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding) as ValorPagamento,
      Sum(Isnull(d.ValorPagamentoSaldoVencido, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding) as ValorPagamentoSaldoVencido,
	  Sum(Isnull(d.ValorPagamentoRegularizacao, 0)) Over (Partition by s.IdSegmento Order by c.Data Rows unbounded preceding) as ValorPagamentoRegularizacao
      From #Segmento s
      Inner join #Dias c on c.MesInicio = s.MesInicio
      Left join #Diario d on d.IdSegmento = s.IdSegmento
                             and d.Data = c.Data) a
Where
    a.Base > 0;    /* dias anteriores à entrada do primeiro contrato do segmento não geram linha */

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
    @NomeTabelaOrigem = 'itau.DevedoresDia360',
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



