CREATE TABLE [etl].[TabelasExpurgo](
	IdTabelaExpurgo int IDENTITY(1,1) constraint PkTabelasExpurgo Unique nonclustered,
	NomeTabela varchar(128) ,
	ColunaData varchar(128),
	MesesRetencao tinyint,
	OrdemExpurgo smallint,
	HoraExpurgo time(3),
	Ativo bit
)