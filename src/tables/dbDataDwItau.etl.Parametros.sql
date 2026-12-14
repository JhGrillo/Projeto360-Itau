CREATE TABLE [etl].[Parametros](
	NomeParametro varchar(64) constraint PkParametro primary key clustered,
	Valor varchar(256),
	Descricao varchar(256)
)