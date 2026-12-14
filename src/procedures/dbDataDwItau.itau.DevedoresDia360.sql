USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcDevedoresDia360]    Script Date: 14/12/2026 14:49:05 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER Procedure [itau].[ProcDevedoresDia360] 
	@DataIni date = null,   /* padrão: hoje - etl.Parametros 'DiasReprocessoResumos' */
	@DataFim date = null    /* padrão: hoje */
as 

------------------------------> Descrição da procedure

/*

     Padrão de escrita: PascalCase
	Nome: ProcFunilUnique360
	Origem: itau.Discador360, itau.DiscadorDigital360, itau.CRM360, itau.Acordos360, itau.Vencimentos360, itau.Acordos360,ìtau.Pagamentos360, itau.BaseMailing360
	Destino: itau.DevedorDia360
	Estratégia: Racalcula a ultima DataAtualizacao dentro do Controle de cargas.
	Regras: Contrato = IdDevedor + IdTitulo. Em cada dia, quantos contratos já tiveram a etapa desde o dia 1 do mês.
			Mailing: contrato conta desde o primeiro dia em que esteve no mailing ou foi trabalhado.
			Faixas do contrato no mês = maior faixa do mês, na ordem das tabelas de faixas (faixa fora delas fica por último).
			SaldoVencido = maior SaldoVencido do contrato no mês, a partir da entrada (e do dia de cada evento).  [VALIDAR]
			Valores de acordo/vencimento/pagamento = acumulado dos valores diários.
    DataCriação: 21/08/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização: 07/10/2026
    Atualizado por: João Henrique Cavalheiro Grillo

    Descrição atualização: (Data, Atualizado por, Descrição, git)

	07/10/2026 João Henrique Cavalheiro Grillo: Foi adicionado a validação de horário de execução onde até as 12h será executado 1 dia anterior, após é realizado o processamento
	do dia atual apenas. Também foi incluído o valor de saldo vencido, valor de acordo, vencimento e pagamento da primeira parcela apenas, por regra de negócio da carteira, pois o WO avaliam o valor
	de regualizacao, e ativo avaliam o valor da primeira parcela do acordo e valor regularização.
	E também foi feito uma mudança no código, onde toda lógica foi aplicado no Cross Apply com intuito de melhorar a legibilidade do código.

*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.DevedoresDia360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DiasReprocesso int,
        @ReferenciaSistema varchar(64),
        @DataFimExclusiva date,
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

Select
    @ReferenciaSistema = Valor
From etl.Parametros
Where
    NomeParametro = 'ReferenciaSistema';

Set @DataFim = Isnull(@DataFim, Convert(date, Getdate()));
Set @DataIni = Isnull(@DataIni, Dateadd(day, -Isnull(@DiasReprocesso, 3), @DataFim));
Set @DataFimExclusiva = Dateadd(day, 1, @DataFim);
Set @ReferenciaSistema = Isnull(@ReferenciaSistema, '000000');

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

/* O analítico nasce da foto da Base360: sem a foto do último dia não há o que resumir */
If not exists (Select 1 From itau.Base360 Where Data = @DataFim)
    Throw 50006, 'itau.Base360 sem foto do dia: execute itau.ProcBase360 antes.', 1;

--------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

Drop table if exists #Devedores
Create table #Devedores (
	IdBase int not null,
	Data date,
	CodigoReferencia int,
	Carteira varchar(64),
	Produto varchar(64),
	SubProduto char(4),
	Cluster char(2),
	IdDevedor int not null,
	CnpjCpf varchar(14),
	RazaoSocialNome varchar(164),
	Plano int,
	NumeroParcela int,
	SaldoVencido money,
	ValorRegularizacao money,
	FaixaAtraso varchar(64),
	FaixaValor varchar(64),
	Entrada int
);

Drop table if exists #Contatos;
Create table #Contatos (
    IdBase int not null,
    DiscagensDiscador int,
    DiscagensDiscadorDigital int,
    ContatoCRM tinyint,
    NoMailing tinyint,
    MailingAtivo tinyint
);

Drop table if exists #Eventos;
Create table #Eventos (
    IdBase int not null,
    Etapa varchar(2) not null,
    Chave bigint not null    /* registro do CRM ou IdAcordo: o Count(Distinct) evita contar o mesmo evento duas vezes */
);

Drop table if exists #Flags;
Create table #Flags (
    IdBase int not null,
    Atendimento smallint,
    CPC smallint,
    Acordo smallint,
    AcordoDireto smallint,
    AcordoIndireto smallint,
    Vencimento smallint,
    Pagamento smallint
);

Drop table if exists #ValoresAcordo;
Create table #ValoresAcordo (
    IdBase int not null,
    Data date not null,
    Tipo varchar(2) not null,
    IdAcordo int not null,
    Prioridade tinyint not null,
    Valor money null
);

Drop table if exists #ValoresBase;
Create table #ValoresBase (
    IdBase int not null,
    ValorAcordo money,
    ValorVencimento money,
    ValorPagamento money
);

------------------------------> Carga da base da janela

Set @Etapa = 'Carga da base da janela';

Insert into #Devedores With(Tablock) (
									  IdBase,
									  Data,
									  CodigoReferencia,
									  Carteira,
									  Produto,
									  SubProduto,
									  Cluster,
									  IdDevedor,
									  CnpjCpf,
									  RazaoSocialNome,
									  Plano,
									  NumeroParcela,
									  SaldoVencido,
									  ValorRegularizacao,
									  FaixaAtraso,
									  FaixaValor,
									  Entrada
									 )
Select
	IdBase,
	Data,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	IdDevedor,
	CnpjCpf,
	RazaoSocialNome,
	Plano,
	NumeroParcela,
	SaldoVencido,
	ValorRegularizacao,
	FaixaAtraso,
	FaixaValor,
	Case when Convert(date, b.DataInclusao) = b.Data then 1 else 0 end
From dbDataDwItau.itau.Base360 b
Where
    Data >= @DataIni
	and Data < @DataFimExclusiva;

Set @LinhasOrigem = @@Rowcount;

Create unique clustered index IxDevedor on #Devedores (IdBase);

------------------------------> Carga do contato (discador, discador digital, CRM, mailing)

Set @Etapa = 'Carga do contato';

Insert into #Contatos (
                        IdBase,
                        DiscagensDiscador,
                        DiscagensDiscadorDigital,
                        ContatoCRM,
                        NoMailing,
                        MailingAtivo
                    )
Select
    t.IdBase,
    Isnull(d.Qtde, 0),
    Isnull(dd.Qtde, 0),
    Case when crm.IdBase is not null then 1 else 0 end,
    Case when m.IdBase is not null then 1 else 0 end,
    Isnull(m.Ativo, 0)
From #Devedores t
Left join (Select
                IdBase,
                Count(*) as Qtde
           From itau.Discador360
           Where
                Data >= @DataIni
				and Data < @DataFimExclusiva
           Group by
                IdBase) d on d.IdBase = t.IdBase
Left join (Select
                IdBase,
                Count(*) as Qtde
           From itau.DiscadorDigital360
           Where
                Data >= @DataIni
				and Data < @DataFimExclusiva
           Group by
                IdBase) dd on dd.IdBase = t.IdBase
Left join (Select distinct
                IdBase
           From itau.CRM360
           Where
                Data >= @DataIni
				and Data < @DataFimExclusiva) crm on crm.IdBase = t.IdBase
Left join (Select
                IdBase,
                Max(Case when IdRetirada is null then 1 else 0 end) as Ativo
           From itau.BaseMailing360
           Where
                Data >= @DataIni
				and Data < @DataFimExclusiva
           Group by
                IdBase) m on m.IdBase = t.IdBase;

Create unique clustered index IxContato on #Contatos (IdBase);

------------------------------> Carga dos eventos do funil

Set @Etapa = 'Carga dos eventos do funil';

/* Etapas: A = Atendimento, C = CPC, AC = Acordo, AD = Acordo direto, AI = Acordo indireto, V = Vencimento, P = Pagamento */

--- | CRM: Atendimento, CPC e Acordo (chave = registro do CRM; no acordo, o IdAcordo quando houver)

Insert into #Eventos (
                        IdBase,
                        Etapa,
                        Chave
                    )
Select
    c.IdBase,
    e.Etapa,
    e.Chave
From itau.CRM360 c
Inner join #Devedores t on t.IdBase = c.IdBase
/* Acordo do CRM já cancelado no dia (ou antes) em Acordos360 não vale */
Left join (Select distinct
                IdBase,
                IdAcordo
           From itau.Acordos360
           Where
                Data >= @DataIni
				and Data < @DataFimExclusiva
                and DataCancelamento is not null
                and Convert(date, DataCancelamento) <= Data) x on x.IdBase = c.IdBase
                                                                and x.IdAcordo = c.IdAcordo
Cross apply (Values ('A', c.Atendimento, c.IdCRM),
                    ('C', c.CPC, c.IdCRM),
                    ('AC', Case when x.IdAcordo is null then c.Acordo else 0 end, Isnull(Convert(bigint, c.IdAcordo), -c.IdCRM)),
                    (Case when Isnull(c.Referencia, '') <> @ReferenciaSistema then 'AD' else 'AI' end, Case when x.IdAcordo is null then c.Acordo else 0 end, Isnull(Convert(bigint, c.IdAcordo), -c.IdCRM))
            ) e (Etapa, Flag, Chave)
Where
    c.Data >= '2026-11-30'
    and c.Data < Getdate()
    and e.Flag = 1;

--- | Acordo válido (1ª parcela, não cancelada no dia nem antes). Atendimento e CPC por acordo são tratados no Insert final (mínimo 1)

Insert into #Eventos (
                        IdBase,
                        Etapa,
                        Chave
                    )
Select
    a.IdBase,
    e.Etapa,
    a.IdAcordo
From itau.Acordos360 a
Inner join #Devedores t on t.IdBase = a.IdBase
Cross apply (Values ('AC'),
                    (Case when Isnull(a.Referencia, '') <> @ReferenciaSistema then 'AD' else 'AI' end)
            ) e (Etapa)
Where
    a.Data >= @DataIni
	and a.Data < @DataFimExclusiva
    and a.NumeroParcela = 1
    and (a.DataCancelamento is null or Convert(date, a.DataCancelamento) > a.Data);

--- | Vencimento (1ª parcela não cancelada no dia nem antes)

Insert into #Eventos (
                        IdBase,
                        Etapa,
                        Chave
                    )
Select
    v.IdBase,
    'V',
    v.IdAcordo
From itau.Vencimentos360 v
Inner join #Devedores t on t.IdBase = v.IdBase
Where
    v.Data >= @DataIni
	and v.Data < @DataFimExclusiva
    and v.NumeroParcela = 1
    and (v.DataCancelamento is null or Convert(date, v.DataCancelamento) > v.Data);

--- | Pagamento (1ª parcela): também conta como Vencimento

Insert into #Eventos (
                        IdBase,
                        Etapa,
                        Chave
                    )
Select
    p.IdBase,
    e.Etapa,
    p.IdAcordo
From itau.Pagamentos360 p
Inner join #Devedores t on t.IdBase = p.IdBase
Cross apply (Values ('P'), ('V')) e (Etapa)
Where
    p.Data >= @DataIni
	and p.Data < @DataFimExclusiva
    and p.NumeroParcela = 1;

--- | Quantidade por contrato (1 linha por IdBase): eventos distintos de cada etapa

Insert into #Flags (
                    IdBase,
                    Atendimento,
                    CPC,
                    Acordo,
                    AcordoDireto,
                    AcordoIndireto,
                    Vencimento,
                    Pagamento
                )
Select
    IdBase,
    Count(Distinct Case when Etapa = 'A' then Chave end),
    Count(Distinct Case when Etapa = 'C' then Chave end),
    Count(Distinct Case when Etapa = 'AC' then Chave end),
    Count(Distinct Case when Etapa = 'AD' then Chave end),
    Count(Distinct Case when Etapa = 'AI' then Chave end),
    Count(Distinct Case when Etapa = 'V' then Chave end),
    Count(Distinct Case when Etapa = 'P' then Chave end)
From #Eventos
Group by
    IdBase;

Create unique clustered index IxFlags on #Flags (IdBase);

--------------------------------> Carga dos valores por acordo distinto

Set @Etapa = 'Carga dos valores por acordo distinto';

Insert into #ValoresAcordo (
                            IdBase,
                            Data,
                            Tipo,
                            IdAcordo,
                            Prioridade,
                            Valor
                        )
Select
    t.IdBase,
    t.Data,
    'AC',
    a.IdAcordo,
    1,
    a.Valor
From itau.Acordos360 a
Inner join #Devedores t on t.IdBase = a.IdBase
Where
    a.Data >= @DataIni
	and a.Data < @DataFimExclusiva
    and a.NumeroParcela = 1
    and (a.DataCancelamento is null or Convert(date, a.DataCancelamento) > a.Data)
Union all
Select
    t.IdBase,
    t.Data,
    'V',
    v.IdAcordo,
    1,
    v.Valor
From itau.Vencimentos360 v
Inner join #Devedores t on t.IdBase = v.IdBase
Where
    v.Data >= @DataIni
	and v.Data < @DataFimExclusiva
    and v.NumeroParcela = 1
    and (v.DataCancelamento is null or Convert(date, v.DataCancelamento) > v.Data)
Union all
/* Pago sem vencimento no dia (pago antes do vencimento) entra no vencimento pelo valor pago */
Select
    t.IdBase,
    t.Data,
    'V',
    p.IdAcordo,
    2,
    p.ValorPago
From itau.Pagamentos360 p
Inner join #Devedores t on t.IdBase = p.IdBase
Where
    p.Data >= @DataIni
	and p.Data < @DataFimExclusiva
    and p.NumeroParcela = 1
Union all
Select
    t.IdBase,
    t.Data,
    'P',
    p.IdAcordo,
    1,
    p.ValorPago
From itau.Pagamentos360 p
Inner join #Devedores t on t.IdBase = p.IdBase
Where
    p.Data >= @DataIni
	and p.Data < @DataFimExclusiva
    and p.NumeroParcela = 1;

/* 1 valor por acordo no dia: o acordo se repete em cada contrato que ele cobre, então o valor fica só na 1ª linha (menor IdBase) */
With Duplicados as (
    Select
        Row_number() Over (Partition by Data, Tipo, IdAcordo Order by Prioridade, IdBase) as Ordem
    From #ValoresAcordo
)
Delete a
From Duplicados a
Where
    Ordem > 1;

Insert into #ValoresBase (
						  IdBase,
						  ValorAcordo,
						  ValorVencimento,
						  ValorPagamento
                         )
Select
    IdBase,
    Sum(Case when Tipo = 'AC' then Valor end),
    Sum(Case when Tipo = 'V' then Valor end),
    Sum(Case when Tipo = 'P' then Valor end)
From #ValoresAcordo
Group by
    IdBase;

Create unique clustered index IxValoresBase on #ValoresBase (IdBase);

------------------------------> Persistencia final

--Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Substitui os dias da janela

Delete a
From itau.DevedoresDia360 a
Where
    a.Data >= @DataIni
	and a.Data < @DataFimExclusiva;

With DevedorDiaCTE as (	
	Select
		t.Data,
		t.CodigoReferencia,
		t.Carteira,
		t.Produto,
		t.SubProduto,
		t.Cluster,
		t.IdDevedor,
		t.CnpjCpf,
		t.RazaoSocialNome,
		t.Plano,
		t.NumeroParcela,
		t.SaldoVencido,
		t.ValorRegularizacao,
		t.FaixaAtraso,
		t.FaixaValor,
		t.Entrada,
		Case when c.MailingAtivo = 1 or (c.NoMailing = 1 and c.DiscagensDiscador > 0) then 1 else 0 end as Mailing,
		Case when c.DiscagensDiscador > 0 or c.DiscagensDiscadorDigital > 0 or c.ContatoCRM = 1 or Isnull(f.Acordo, 0) > 0 then 1 else 0 end as Trabalhado,
		c.DiscagensDiscador,
		c.DiscagensDiscadorDigital,
		Case when Isnull(f.Atendimento, 0) = 0 and Isnull(f.Acordo, 0) > 0 then 1 else Isnull(f.Atendimento, 0) end as Atendimento,
		Case when Isnull(f.CPC, 0) = 0 and Isnull(f.Acordo, 0) > 0 then 1 else Isnull(f.CPC, 0) end as CPC,
		Isnull(f.Acordo, 0) as Acordo,
		Isnull(f.AcordoDireto, 0) as AcordoDireto,
		Isnull(f.AcordoIndireto, 0) as AcordoIndireto,
		v.ValorAcordo,
		Case when f.Acordo > 0 then SaldoVencido end as ValorAcordoSaldoVencido,
		Case When f.Acordo > 0 Then ValorRegularizacao end as ValorAcordoRegularizacao,
		Isnull(f.Vencimento, 0) as Vencimento,
		v.ValorVencimento as ValorVencimento,
		Case when f.Vencimento > 0 then t.SaldoVencido end as ValorVencimentoSaldoVencido,
		Case when f.Vencimento > 0 then t.ValorRegularizacao end as ValorVencimentoRegularizacao,
		Isnull(f.Pagamento, 0) as Pagamento,
		v.ValorPagamento,
		Case when f.Pagamento > 0 then t.SaldoVencido end as ValorPagamentoSaldoVencido,
		Case when f.Pagamento > 0 then t.ValorRegularizacao end as ValorPagamentoRegularizacao
	From #Devedores t
	Inner join #Contatos c on c.IdBase = t.IdBase
	Left join #Flags f on f.IdBase = t.IdBase
	Left join #ValoresBase v on v.IdBase = t.IdBase
)

--- | Insere o analítico (quantidade por contrato)

Insert into itau.DevedoresDia360 (
								  Data,
								  CodigoReferencia,
								  Carteira,
								  Produto,
								  SubProduto,
								  Cluster,
								  IdDevedor,
								  CnpjCpf,
								  RazaoSocialNome,
								  Plano,
								  NumeroParcela,
								  SaldoVencido,
								  ValorRegularizacao,
								  FaixaAtraso,
								  FaixaValor,
								  Entrada,
								  Mailing,
								  Trabalhado,
								  DiscagensDiscador,
								  DiscagensDiscadorDigital,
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
	Data,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	IdDevedor,
	CnpjCpf,
	RazaoSocialNome,
	Sum(Plano),
	Sum(NumeroParcela),
	Sum(SaldoVencido),
	Sum(ValorRegularizacao),
	FaixaAtraso,
	FaixaValor,
	Entrada,
	Sum(Mailing),
	Sum(Trabalhado),
	Sum(DiscagensDiscador),
	Sum(DiscagensDiscadorDigital),
	Sum(Atendimento),
	Sum(CPC),
	Sum(Acordo),
	Sum(AcordoDireto),
	Sum(AcordoIndireto),
	Sum(ValorAcordo),
	Sum(ValorAcordoSaldoVencido),
	Sum(ValorAcordoRegularizacao),
	Sum(Vencimento),
	Sum(ValorVencimento),
	Sum(ValorVencimentoSaldoVencido),
	Sum(ValorVencimentoRegularizacao),
	Sum(Pagamento),
	Sum(ValorPagamento),
	Sum(ValorPagamentoSaldoVencido),
	Sum(ValorPagamentoRegularizacao)
From DevedorDiaCTE
Group by
	Data,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	IdDevedor,
	CnpjCpf,
	RazaoSocialNome,
	FaixaAtraso,
	FaixaValor,
	Entrada;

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
    @NomeTabelaOrigem = 'itau.Base360 + fatos',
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
