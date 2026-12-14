USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcCRM360]    Script Date: 14/12/2026 14:48:54 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER procedure [itau].[ProcCRM360] 
	@DataReprocessamento date = null  /* opcional: reprocessa uma data específica */
as

----------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
	Nome: ProcCRM360
	Origem: misitau.misitau.dbo.Ocorrencias, Eventos, TiposOcorrencias, TiposEventos, Ligacoes, OrigensLigacoes, Usuarios
	Destino: itau.CRM360
	Estratégia: Incremental do dia (1 linha por TipoRegistro + IdRegistroOrigem), ligado ao IdBase da foto do dia.
	Regras: Atendimento = IdOrigem fora de (1, 5) ou com acordo | CPC = IdClassificacao 1 | Acordo = IdAcordo preenchido
		DataCriação: 07/08/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização: 13/08/2026
    Atualizado por: João Henrique Cavalheiro Grillo

    Descrição atualização: (Data, Atualizado por, Descrição, git)
	13/08/2026 João Henrique Cavalheiro Grillo: Incluido na tabela as marcações de Atendimento, CPC e Acordo.
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.CRM360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DataRef date = Coalesce(@DataReprocessamento, Convert(date, Getdate())),
        @LinhasOrigem int = 0,
        @LinhasInseridas int = 0,
        @LinhasAtualizadas int = 0,
        @LinhasDescartadas int = 0,
        @MensagemErro varchar(max),
        @NumeroErro int,
        @LinhaErro int;

/* Inicia o controle de logs */
Exec log.ProcControles
    @TipoLog = 'Execucao',
    @NomeProcedure = @NomeProcedure,
    @StatusExecucao = 'Executando',
    @IdExecucao = @IdExecucao Output;

Begin Try

------------------------------> Validação do controle de carga

Set @Etapa = 'Validacao do controle de carga';

If not exists (Select 1 From etl.ControleCarga Where NomeTabela = @NomeTabela)
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

------------------------------> Validação da foto do dia

Set @Etapa = 'Validacao da foto do dia';

/* As tabelas filhas dependem do IdBase: sem a foto do dia (pan.ProcBase360) não há o que ligar */
If not exists (Select 1 From itau.Base360 Where Data = @DataRef)
    Throw 50006, 'itau.Base360 sem foto do dia: execute itau.ProcBase360 antes.', 1;

------------------------------> Criação de tabelas

Set @Etapa = 'Criacao das tabelas temporarias';

If Object_id('Tempdb..#CRM') Is not null Drop table #CRM;
Create table #CRM (
	IdBase int,
	Data datetime,
	IdDevedor int,
	IdTitulo int,
	CodigoOcorrencia varchar(32),
	TipoOcorrencia varchar(64),
	IdLigacao int,
	IdOrigemLigacao char(2),
	DDD char(2),
	Numero char(9),
	Chave varchar(256),
	IdAcordo int,
	Referencia varchar(64),
	Atendimento int,
	CPC int,
	Acordo int,
	IdOrigem int,
	IdClassificacao int
);

------------------------------> Insere dados em tabelas

--- | CRM

/* Ocorrências */
Insert into #CRM (
					Data,
					IdDevedor,
					IdTitulo,
					CodigoOcorrencia,
					TipoOcorrencia,
					IdLigacao,
					IdOrigemLigacao,
					DDD,
					Numero,
					Chave,
					IdAcordo,
					Referencia,
					IdOrigem,
					IdClassificacao
					)
Select
	a.DataOcorrencia,
	a.IdDevedor,
	a.IdTitulo,
	b.CodigoOcorrencia,
	b.TipoOcorrencia,
	c.IdLigacao,
	c.IdOrigemLigacao,
	c.DDDLigacao,
	c.NumeroLigacao,
	c.Chave,
	a.IdAcordo,
	d.Referencia,
	a.IdOrigem,
	b.IdClassificacao
From misitau.misitau.dbo.Ocorrencias a With(nolock)
Inner join misitau.misitau.dbo.TiposOcorrencias b With(nolock) on a.IdTipoOcorrencia = b.IdTipoOcorrencia
Left join misitau.misitau.dbo.Ligacoes c With(nolock) on a.IdLigacao = c.IdLigacao
Left join misitau.misitau.dbo.Usuarios d With(nolock) on a.IdUsuarioInclusao = d.IdUsuario
Where
	a.DataOcorrencia >= @DataRef
	and a.DataOcorrencia < Dateadd(day, 1, @DataRef);

Set @LinhasOrigem = @@RowCount;

/* Eventos */
Insert into #CRM (
				  Data,
				  IdDevedor,
				  IdTitulo,
				  CodigoOcorrencia,
				  TipoOcorrencia,
				  IdLigacao,
				  IdOrigemLigacao,
				  DDD,
				  Numero,
				  Chave,
				  Referencia,
				  IdOrigem,
				  IdClassificacao
				 )
Select
	a.DataEvento,
	a.IdDevedor,
	a.IdTitulo,
	b.CodigoEvento,
	b.TipoEvento,
	c.IdLigacao,
	c.IdOrigemLigacao,
	c.DDDLigacao,
	c.NumeroLigacao,
	c.Chave,
	d.Referencia,
	a.IdOrigem,
	b.IdClassificacao
From misitau.misitau.dbo.Eventos a With(nolock)
Inner join misitau.misitau.dbo.TiposEventos b With(nolock) on a.IdTipoEvento = b.IdTipoEvento
Left join misitau.misitau.dbo.Ligacoes c With(nolock) on a.IdLigacao = c.IdLigacao
Left join misitau.misitau.dbo.Usuarios d With(nolock) on a.IdUsuarioInclusao = d.IdUsuario
Where
	a.DataEvento >= @DataRef
	and a.DataEvento < Dateadd(day, 1, @DataRef);

Set @LinhasOrigem += @@RowCount;

Create nonclustered index IxCRM on #CRM (Data);

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

/* Registros sem título/devedor na foto do dia não geram IdBase */
Select
    @LinhasDescartadas = Count(*)
From #CRM a
Where
    Not exists (Select 1
                From itau.Base360 b
                Where 
                    b.Data = @DataRef
                    and b.IdDevedor = a.IdDevedor
                    and b.IdTitulo = a.IdTitulo);

Begin Transaction;

--- | Tabela fisica

Insert into dbDataDwItau.itau.CRM360 (
									  IdBase,
									  Data,
									  IdDevedor,
									  IdTitulo,
									  CodigoOcorrencia,
									  TipoOcorrencia,
									  IdLigacao,
									  IdOrigemLigacao,
									  DDD,
									  Numero,
									  Chave,
									  IdAcordo,
									  Referencia,
									  Atendimento,
									  CPC,
									  Acordo
									)
Select
	b.IdBase,
	a.Data,
	a.IdDevedor,
	a.IdTitulo,
	a.CodigoOcorrencia,
	a.TipoOcorrencia,
	a.IdLigacao,
	a.IdOrigemLigacao,
	a.DDD,
	a.Numero,
	a.Chave,
	a.IdAcordo,
	a.Referencia,
	a.Atendimento,
	a.CPC,
	a.Acordo
From #CRM a
inner join itau.Base360 b on b.Data = @DataRef
							 and b.IdDevedor = a.IdDevedor
							 and b.IdTitulo = a.IdTitulo
Where
	Not exists (Select 1
				From dbDataDwItau.itau.CRM360 b With(nolock)
				Where
					a.IdBase = b.IdBase
					and a.Data = b.Data);

Set @LinhasInseridas = @@RowCount;

--- | Atualiza o controle de carga na mesma transação (dado e controle andam juntos)

Update etl.ControleCarga
Set UltimaDataAtualizacao = Case 
                                when @DataRef > Isnull(Convert(date, UltimaDataAtualizacao), '19000101')
                                then Convert(datetime2(3), @DataRef)
                                else UltimaDataAtualizacao 
                            end,
    DataUltimaCarga = Getdate(),
    IdUltimaExecucao = @IdExecucao
Where
    NomeTabela = @NomeTabela;

Commit Transaction;

------------------------------> Controles de log

Set @Etapa = 'Controles de log';

/* Grava volumetria (LinhasTotaisDestino é calculado pela log.ProcControles) */
Exec log.ProcControles
    @TipoLog = 'Volumetria',
    @IdExecucao = @IdExecucao,
    @NomeTabelaOrigem = 'misitau.dbo.Ocorrencias + Eventos',
    @NomeTabelaDestino = @NomeTabela,
    @LinhasOrigem = @LinhasOrigem,
    @LinhasInseridas = @LinhasInseridas,
    @LinhasAtualizadas = @LinhasAtualizadas,
    @LinhasDescartadas = @LinhasDescartadas;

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

    /* Propaga o erro: o orquestrador precisa saber que falhou */
    Throw;

End Catch;