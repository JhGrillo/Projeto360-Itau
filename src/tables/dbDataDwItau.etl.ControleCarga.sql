CREATE TABLE [etl].[ControleCarga](
	NomeTabela varchar(128) constraint PkControleCarga primary key nonclustered,
	NomeProcedure varchar(128) constraint UxControleCargaProcedure unique clustered,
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