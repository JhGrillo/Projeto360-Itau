CREATE TABLE log.ControleExpurgo (
	IdControleExpurgo int IDENTITY(1,1) constraint PkControleExpurgo primary key clustered,
	IdTabelaExpurgo int,
	NomeTabela varchar(64),
	DataExecucao datetime
)