CREATE TABLE [ETL].[ControleCarga](
	NomeTabela varchar(128) constraint unique PkUsuario primary key clustered,
	NomeProcedure varchar(128),
	TipoCarga varchar(20),
	OrdemExecucao smallint,
	Ativo bit,
	UltimoId bigint,
	UltimaDataAtualizacao datetime2(3),
	DataInicioCarga date,
	MargemMinutos smallint,
	DiasReprocessamento smallint,
	FrequenciaMinutos smallint,
	CargaDoDia bit,
	DataUltimaCarga datetime2(3),
	IdUltimaExecucao int
)