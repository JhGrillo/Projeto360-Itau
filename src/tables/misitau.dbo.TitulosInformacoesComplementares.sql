CREATE TABLE [dbo].[TitulosInformacoesComplementares](
	IdTituloInformacaoComplementar int constraint PkTitulosInformacoesComplementares primary key clustered,
	DataInclusao datetime,
	IdUsuarioInclusao int,
	DataAtualizacao datetime,
	IdUsuarioAtualizacao int,
	IdTitulo int,
	CodigoClusterScore varchar(4),
	AreaNegocio varchar(2),
	NomeProduto varchar(100),
	ValorContratoAtualizado money
)