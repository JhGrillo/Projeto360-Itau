CREATE TABLE [log].[TabelasControleExpurgo](
	IdTabelaExpurgo int IDENTITY(1,1) constraint PkTabelasControleExpurgo primary key clustered,
	NomeTabela varchar(64) NULL,
	HoraExpurgo time(7) NULL
)