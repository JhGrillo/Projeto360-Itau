Create table dbo.Parcelas (
	IdParcela int constraint PkParcelas primary key,
	IdTitulo int,
	IdOrigem tinyint,
	NumeroParcela smallint,
	IdSituacaoParcela char(1),
	ValorPrincipal money,
	DataVencimento datetime,
	DataDevolucao datetime,
	DataInclusao datetime,
	IdUsuarioInclusao int,
	DataAtualizacao datetime,
	IdUsuarioAtualizacao int
);