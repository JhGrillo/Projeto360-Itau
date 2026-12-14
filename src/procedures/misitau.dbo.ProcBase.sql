/****** Object:  StoredProcedure [dbo].[ProcBase]    Script Date: 14/12/2026 11:57:18 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER Procedure [dbo].[ProcBase] 
   @HoraInicio time(0) = '07:30'  /* antes desse horário a procedure não monta a base do dia */ 
as 

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcBase
    Origem: dbo.Parcelas, dbo.Titulos, dbo.Carteiras, dbo.Produtos, dbo.Devedores, dbo.TitulosInformacoesComplementares
    Destino: dbo.Base
    Estratégia: Cópia do dia (CargaDoDia = 1) com sincronização. A partir de @HoraInicio monta a base de contratos com parcela
                aberta; nas cargas seguintes atualiza o que mudou, inclui os títulos novos e marca como retirado (Retirado = 1,
                DataRetirada) os que entraram na base e não têm mais parcela aberta. Não apaga: a retirada fica registrada.
                Um título retirado que voltar a ter parcela aberta volta para Retirado = 0.
                Expurgo no final do dia (etl.TabelasExpurgo); no outro dia o fluxo recomeça.
    DataCriação: 04/08/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização: 20/10/2026
    Atualizado por: João Henrique Cavalheiro Grillo

    Descrição atualização: (Data, Atualizado por, Descrição, git)

    04/08/2026 João Henrique Cavalheiro Grillo: Foi retirado da procedure colunas que realizavam calculos
    com regras de negócios, pois a ideia de procedure ProcBase é armazenar dados de clientes ativos, qualquer calculo
    de regra de negócio é feito no processo que usara a dbo.Base como origem.

    02/10/2026 Leonardo Matheus Talarico: Foi adicionado dentro do codigo um trecho que verificará a média da volumetria das últimas atualizações e
    também a máxima volumetria dos ultimos 3 meses diariamente. Caso a quantidade de Linhas atualizadas e inseridas na tabela final for maior que
    as atualizações recentes e também maior que 75% do que a média histórica, é lido somente 10% da tabela de destino e é recalculado a distribuição
    dos dados ao atualizar as métricas do otimizador de consultas

	20/10/2026 João Henrique Cavalheiro Grillo: Incluido coluna NomeProduto.
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.Base',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @Agora datetime2(3) = log.FnDataHoraAtual(),
        @Data date,
        @LinhasOrigem int = 0,
        @LinhasInseridas int = 0,
        @LinhasAtualizadas int = 0,
        @LinhasRetiradas int = 0,
        @MensagemErro varchar(max),
        @NumeroErro int,
        @LinhaErro int;

Set @Data = Convert(date, @Agora);

/* Antes do horário de início não faz nada (nem registra execução): o job continua tentando a cada ciclo */
If Convert(time(0), @Agora) < @HoraInicio
    Return;

/* Inicia o controle de logs */
Exec log.ProcControles
    @TipoLog = 'Execucao',
    @NomeProcedure = @NomeProcedure,
    @StatusExecucao = 'Executando',
    @IdExecucao = @IdExecucao Output;

Begin Try

------------------------------> Validacao

Set @Etapa = 'Validacao do controle de carga';

If not exists (Select 1 From etl.ControleCarga Where NomeTabela = @NomeTabela)
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

/* Sem parcela aberta em dbo.Parcelas (expurgo ainda não recarregado ou falha na carga): não sincroniza,
   para não marcar a base inteira como retirada */
If not exists (Select 1 From dbo.Parcelas Where IdSituacaoParcela = 'A')
    Throw 50005, 'Nenhuma parcela aberta em dbo.Parcelas: carga da base adiada.', 1;

------------------------------> Criacao das tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

--- | Parcelas

If Object_id('Tempdb..#Parcelas') Is not null Drop table #Parcelas;
Create table #Parcelas (
    IdTitulo int constraint PkParcelasTeste primary key,
    NumeroParcela int,
    ValorPrincipal money,
    Risco money,
    SaldoVencido money,
    DataVencimento datetime,
    DataInclusao datetime,
    DataReabertura datetime
);

--- | Titulos

If Object_id('Tempdb..#Titulos') Is not null Drop table #Titulos;
Create table #Titulos (
    IdTitulo int constraint PkTitulosIndex primary key,
    NumeroContrato varchar(32),
    IdDevedor int,
    IdCarteira smallint,
    IdProduto smallint,
    Plano smallint,
    ValorContratoAtualizado money,
    AreaNegocio varchar(2),
    CodigoClusterScore varchar(4),
	NomeProduto varchar(100)
);

--- | Devedores titulos

If Object_id('Tempdb..#DevedoresTitulos') Is not null Drop table #DevedoresTitulos;
Create table #DevedoresTitulos (
    IdDevedor int constraint PkDevedoresTituloIndex primary key
);

--- | Devedores

If Object_id('Tempdb..#Devedores') Is not null Drop table #Devedores;
Create table #Devedores (
    IdDevedor int constraint PkDevedoresIndex primary key,
    CnpjCpf varchar(14),
    RazaoSocialNome varchar(128)
);

--- | Carteiras

If Object_id('Tempdb..#Carteiras') Is not null Drop table #Carteiras;
Create table #Carteiras (
    IdCarteira smallint constraint PkCarteiraIndex primary key,
    CodigoReferencia smallint,
    Carteira varchar(64)
);

--- | Produtos

If Object_id('Tempdb..#Produtos') Is not null Drop table #Produtos;
Create table #Produtos (
    IdProduto smallint constraint PkProdutosIndex primary key,
    Produto varchar(64)
);

--- | Escob

If Object_id('Tempdb..#Escob') Is not null Drop table #Escob;
Create table #Escob (
    IdTitulo int constraint PkEscobIndex primary key,
    Cluster varchar(4)
);

--- | Propensao

If Object_id('Tempdb..#Propensao') Is not null Drop table #Propensao;
Create table #Propensao (
    IdTitulo int constraint PkPropensaoIndex primary key,
    Cluster varchar(4)
);
 
--- | Extrato

If Object_id('Tempdb..#Base') Is not null Drop table #Base;
Create table #Base (
    CodigoReferencia smallint,
    Carteira varchar(64),
    Produto varchar(64),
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
    Risco money,
    SaldoVencido money,
    ValorRegularizacao money,
    AreaNegocio varchar(2),
	NomeProduto varchar(100)
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Parcelas

Insert into #Parcelas With(Tablock) (
                                      IdTitulo,
                                      NumeroParcela,
                                      ValorPrincipal,
                                      Risco,
                                      SaldoVencido,
                                      DataVencimento,
                                      DataInclusao,
                                      DataReabertura
                                    )
Select
	a.IdTitulo,
	Min(a.NumeroParcela) as NumeroParcela,
	Min(a.ValorPrincipal) as ValorPrincipal,
	Sum(a.ValorPrincipal) as Risco,
	Sum(Case when a.DataVencimento < @Data then Coalesce(a.ValorPrincipal,0) end) as SaldoVencido,
	Min(a.DataVencimento) as DataVencimento,
	Max(a.DataInclusao) as DataInclusao,
    Max(b.DataReabertura) as DataReabertura
From misitau.dbo.Parcelas a 
Left join misitau.dbo.ParcelasInformacoesComplementares b on a.IdParcela = b.IdParcela
Where
	a.IdSituacaoParcela = 'A'
Group by
	a.IdTitulo;

Set @LinhasOrigem = @@RowCount;

--- | Titulos

Insert into #Titulos With(Tablock) (
                                     IdTitulo,
                                     NumeroContrato,
                                     IdDevedor,
                                     IdCarteira,
                                     IdProduto,
                                     Plano,
                                     ValorContratoAtualizado,
                                     AreaNegocio,
                                     CodigoClusterScore,
					                 NomeProduto
                                    )
Select
	a.IdTitulo,
    a.NumeroContrato,
	a.IdDevedor,
	a.IdCarteira,
	a.IdProduto,
	a.Plano,
	b.ValorContratoAtualizado,
    b.AreaNegocio,
    b.CodigoClusterScore,
	b.NomeProduto
From misitau.dbo.Titulos a
Left join misitau.dbo.TitulosInformacoesComplementares b on a.IdTitulo = b.IdTitulo
Inner join #Parcelas c on a.IdTitulo = c.IdTitulo;

--- | Devedores titulos

Insert into #DevedoresTitulos With(Tablock)(
                                            IdDevedor
                                           )
Select distinct
    IdDevedor
From #Titulos;

--- | Devedores

Insert into #Devedores With(Tablock)(
                                    IdDevedor,
                                    CnpjCpf,
                                    RazaoSocialNome
                                    )
Select
    a.IdDevedor,
    CnpjCpf,
    RazaoSocialNome
From misitau.dbo.Devedores a
Inner join #DevedoresTitulos b on a.IdDevedor = b.IdDevedor;

--- | Carteiras

Insert into #Carteiras With(Tablock) (
                                       IdCarteira,
                                       CodigoReferencia,
                                       Carteira
                                      )
Select
    IdCarteira,
    CodigoReferencia,
    Carteira
From misitau.dbo.Carteiras;

--- | Produtos

Insert into #Produtos With(Tablock) (
                                     IdProduto,
                                     Produto
                                    )
Select
    IdProduto,
    Produto
From misitau.dbo.Produtos;

--- | Escob

Insert into #Escob With(Tablock)(
                                IdTitulo,
                                Cluster
                                )
Select
    a.IdTitulo,
    Cluster
From misitau.dbo.Escob a
Inner join #Parcelas b on a.IdTitulo = b.IdTitulo;

--- | Propensao

Insert into #Propensao With(Tablock)(
                                     IdTitulo,
                                     Cluster
                                    )
Select
    a.IdTitulo,
    Cluster
From misitau.dbo.Propensao a
Inner join #Parcelas b on a.IdTitulo = b.IdTitulo;

--- | Extrato

Insert into #Base With(Tablock) (
                                 CodigoReferencia,
                                 Carteira,
                                 Produto,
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
                                 AreaNegocio,
				                 NomeProduto
                                )
Select
    d.CodigoReferencia,
    d.Carteira,
    e.Produto,
    Case 
        when Coalesce(b.CodigoClusterScore, esc.Cluster, prop.Cluster) In ('A0', 'A00')				 Then 'A0'
        when Coalesce(b.CodigoClusterScore, esc.Cluster, prop.Cluster) In ('A1', 'A01')				 Then 'A1'
        when Coalesce(b.CodigoClusterScore, esc.Cluster, prop.Cluster) In ('A2', 'A02')				 Then 'A2'
        when Coalesce(b.CodigoClusterScore, esc.Cluster, prop.Cluster) In ('A3', 'A03', 'A04', 'A4') Then 'A3'
        when Coalesce(b.CodigoClusterScore, esc.Cluster, prop.Cluster) In ('W1', 'W01')				 Then 'W1'
        when Coalesce(b.CodigoClusterScore, esc.Cluster, prop.Cluster) In ('W2', 'W02')				 Then 'W2'
        when Coalesce(b.CodigoClusterScore, esc.Cluster, prop.Cluster) In ('W3', 'W03')				 Then 'W3'
        when Coalesce(b.CodigoClusterScore, esc.Cluster, prop.Cluster) In ('W4', 'W04')				 Then 'W4' 
    end as Cluster,
    c.IdDevedor,
    c.CnpjCpf,
    b.IdTitulo,
    b.NumeroContrato,
    c.RazaoSocialNome,
    b.Plano,
    a.NumeroParcela,
    Coalesce(a.DataReabertura, a.DataInclusao) as DataInclusao,
    a.DataVencimento,
    a.Risco,
    a.SaldoVencido,
    b.ValorContratoAtualizado as ValorRegularizacao,
    b.AreaNegocio,
	b.NomeProduto
From #Parcelas a
Inner join #Titulos b on a.IdTitulo = b.IdTitulo
Inner join #Devedores c on b.IdDevedor = c.IdDevedor
Inner join #Carteiras d on b.IdCarteira = d.IdCarteira
Inner join #Produtos e on b.IdProduto = e.IdProduto
Left join #Escob esc on a.IdTitulo = esc.IdTitulo
Left join #Propensao prop on a.IdTitulo = prop.IdTitulo;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa título repetido (ex.: duas informações complementares para o mesmo título) */
Create unique clustered index CxStgBase on #Base (IdTitulo);

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza o que mudou e reativa título retirado que voltou a ter parcela aberta (Except trata Null corretamente)

Update a
Set a.CodigoReferencia = b.CodigoReferencia,
    a.Carteira = b.Carteira,
    a.Produto = b.Produto,
    a.Cluster = b.Cluster,
    a.IdDevedor = b.IdDevedor,
    a.RazaoSocialNome = b.RazaoSocialNome,
    a.Plano = b.Plano,
    a.NumeroParcela = b.NumeroParcela,
    a.DataInclusao = b.DataInclusao,
    a.DataVencimento = b.DataVencimento,
    a.Risco = b.Risco,
    a.SaldoVencido = b.SaldoVencido,
    a.ValorRegularizacao = b.ValorRegularizacao,
    a.AreaNegocio = b.AreaNegocio,
	a.NomeProduto = b.NomeProduto
From dbo.Base a
inner join #Base b on a.IdTitulo = b.IdTitulo
Where 
    Exists (Select a.CodigoReferencia, a.Carteira, a.Produto, a.Cluster, a.IdDevedor, a.CnpjCpf, a.IdTitulo, a.NumeroContrato, a.RazaoSocialNome, 
                   a.Plano, a.NumeroParcela, a.DataInclusao, a.DataVencimento, a.Risco, a.SaldoVencido, a.ValorRegularizacao, a.AreaNegocio, a.NomeProduto
            Except
           Select b.CodigoReferencia, b.Carteira, b.Produto, b.Cluster, b.IdDevedor, b.CnpjCpf, b.IdTitulo, b.NumeroContrato, b.RazaoSocialNome, 
                   b.Plano, b.NumeroParcela, b.DataInclusao, b.DataVencimento, b.Risco, b.SaldoVencido, b.ValorRegularizacao, b.AreaNegocio, b.NomeProduto)

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere títulos novos

Insert into misitau.dbo.Base (
                              CodigoReferencia,
                              Carteira,
                              Produto,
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
                              AreaNegocio,
							  NomeProduto
                            )
Select
    CodigoReferencia,
    Carteira,
    Produto,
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
    AreaNegocio,
	NomeProduto
From #Base a
Where 
    Not Exists (Select 1
                From dbo.Base b
                Where 
                    a.IdTitulo = b.IdTitulo);

Set @LinhasInseridas = @@Rowcount;

--- | Marca como retirado quem estava na base e não tem mais parcela aberta

Update d
Set d.Retirado = 1,
    d.DataRetirada = @Agora
From dbo.Base d
Where
    d.Retirado = 0
    and Not exists (Select 1
                    From #Base s
                    Where
                        s.IdTitulo = d.IdTitulo);

Set @LinhasRetiradas = @@Rowcount;

--- | Atualiza controle de carga na mesma transação

Update etl.ControleCarga
Set DataUltimaCarga = log.FnDataHoraAtual(),
    IdUltimaExecucao = @IdExecucao
Where
    NomeTabela = @NomeTabela;

Commit Transaction;

------------------------------> Atualizacao de estatisticas

Set @Etapa = 'Atualizacao de estatisticas';

/* Atualiza quando a modificação acumulada passa de 10% das linhas */
If Exists (Select 1
           From sys.stats a
           Cross apply sys.dm_db_stats_properties(a.object_id, a.stats_id) b
           Where
               a.object_id = Object_id(@NomeTabela)
               and b.modification_counter >= b.rows * 0.10)
    Update statistics dbo.Base With sample 10 percent;

------------------------------> Controles de log

Set @Etapa = 'Controles de log';

/* Grava volumetria controles de log (LinhasDescartadas registra os títulos marcados como retirados) */
Exec log.ProcControles
    @TipoLog = 'Volumetria',
    @IdExecucao = @IdExecucao,
    @NomeTabelaOrigem = 'dbo.Parcelas',
    @NomeTabelaDestino = @NomeTabela,
    @LinhasOrigem = @LinhasOrigem,
    @LinhasInseridas = @LinhasInseridas,
    @LinhasAtualizadas = @LinhasAtualizadas,
    @LinhasDescartadas = @LinhasRetiradas;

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