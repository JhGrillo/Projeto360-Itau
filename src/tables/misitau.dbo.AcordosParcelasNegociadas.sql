Create table misitau.dbo.AcordosParcelasNegociadas (
	IdAcordoParcelaNegociada int constraint PkAcordosParcelasNegociadas primary key clustered,
	IdAcordo int NULL,
	IdTitulo int NULL,
	IdParcela int NULL,
	ValorHonorariosAtualizado money NULL,
	ValorHonorariosCampanha money NULL,
	ValorHonorariosCobrado money NULL
);
