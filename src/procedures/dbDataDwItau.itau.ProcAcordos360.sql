USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcAcordos360]    Script Date: 14/12/2026 14:47:44 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

ALTER   procedure [itau].[ProcAcordos360]
    @DataReprocessamento date = null  /* opcional: reprocessa uma data específica */
as

------------------------------> Descrição da procedure

/*
	Padrão de escrita: PascalCase
	Nome: ProcAcordos360
	Origem: misitau.misitau.dbo.Acordos, TiposAcordos, StatusAcordos, OrigensAcordos, AcordosParcelasNegociadas, AcordosParcelasPagar, Usuarios
	Destino: itau.Acordos360
	Estratégia: Incremental do dia (acordos incluídos hoje, na foto do dia da inclusão) + atualização de status/cancelamento
				dos acordos já gravados. Acordo com vários títulos repete a parcela em cada título.
	DataCriação: 07/08/2026
	Criado por: Leonardo Matheus Talarico
	DataAtualização: 12/08/2026
	Atualizado por: Leonardo Matheus Talarico

	Descrição atualização: (Data, Atualizado por, Descrição, git)

	12/08/2026 Leonardo Matheus Talarico: Foi atualizado a forma que as informações de IdOrigemAcordos eram inseridas na tabela, para garantir uma boa performance nas jobs.

	17/08/2026 João Henrique Cavalheiro Grillo: Realizado o refatoramento da procedure, consolidando o carregamento dos dados, e retirando updates que estavam prejudicando o
	tempo de execução.
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.Acordos360',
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
    Throw 50006, 'itau.Base360 sem foto do dia: execute pan.ProcBase360 antes.', 1;

--------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

Drop table if exists #Acordos;
Create table #Acordos (
	IdAcordos int,
	IdBase int,
	Data datetime,
	IdAcordo int,
	TipoAcordo varchar(32),
	IdDevedor int,
	IdTitulo int,
	Plano int,
	NumeroParcela int,
	Valor money,
	Referencia varchar(64),
	DataInclusao datetime,
	Proposta char(1),
	DataAprovacaoProposta datetime,
	StatusAcordo varchar(64),
	DataCancelamento datetime,
	IdOrigemAcordo char(2)
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Base

Insert into #Acordos With(Tablock) (
									IdAcordo,
									TipoAcordo,
									IdDevedor,
									IdTitulo,
									Plano,
									NumeroParcela,
									Valor,
									Referencia,
									DataInclusao,
									Proposta,
									DataAprovacaoProposta,
									StatusAcordo,
									DataCancelamento,
									IdOrigemAcordo	
								   )
Select distinct
	a.IdAcordo,
	b.TipoAcordo,
	a.IdDevedor,
	c.IdTitulo,
	a.Plano,
	d.NumeroParcela,
	d.Valor,
	e.Referencia,
	a.DataInclusao,
	a.Proposta,
	a.DataAprovacaoProposta,
	f.StatusAcordo,
	a.DataCancelamento,
	g.IdOrigemAcordo	
From misitau.misitau.dbo.Acordos a With(nolock)
Inner join misitau.misitau.dbo.TiposAcordos b With(nolock) on a.IdTipoAcordo = b.IdTipoAcordo
Inner join misitau.misitau.dbo.AcordosParcelasNegociadas c With(nolock) on a.IdAcordo = c.IdAcordo
Inner join misitau.misitau.dbo.AcordosParcelasPagar d With(nolock) on a.IdAcordo = d.IdAcordo
Inner join misitau.misitau.dbo.Usuarios e With(nolock) on a.IdNegociadorResponsavel = e.IdUsuario
Inner join misitau.misitau.dbo.StatusAcordos f With(nolock) on a.IdStatusAcordo = f.IdStatusAcordo
left join (Select 
			  o.IdAcordo,
			  Max(o.IdOrigemAcordo) as IdOrigemAcordo
		   From 
			  misitau.misitau.dbo.OrigemAcordos o With(nolock)
		   Group by
			  o.IdAcordo) g on g.IdAcordo = a.IdAcordo
Where
	a.DataInclusao >= @DataRef
	or a.DataCancelamento >= @DataRef
	or a.DataAprovacaoProposta >= @DataRef;

Set @LinhasOrigem = @@Rowcount;

Create clustered index IxAcordos on #Acordos (IdAcordo, NumeroParcela, IdTitulo);

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

/* Acordos incluídos hoje sem título/devedor na foto do dia (não geram IdBase) */
Select
    @LinhasDescartadas = Count(*)
From #Acordos a
Where
    a.DataInclusao >= @DataRef
    and Not exists (Select 1
                    From itau.Base360 b
                    Where 
                        b.Data = Convert(date, a.DataInclusao)
                        and b.IdDevedor = a.IdDevedor
                        and b.IdTitulo = a.IdTitulo);

Begin Transaction;

--- | Novos: incluídos hoje, ligados à foto do dia da inclusão

Insert into dbDataDwItau.itau.Acordos360 (
										  IdBase,
										  Data,
										  IdAcordo,
										  TipoAcordo,
										  IdDevedor,
										  IdTitulo,
										  Plano,
										  NumeroParcela,
										  Valor,
										  Referencia,
										  Proposta,
										  DataAprovacaoProposta,
										  StatusAcordo,
										  DataCancelamento,
										  IdOrigemAcordo
										 )
Select 
	a.IdBase,
	a.Data,
	a.IdAcordo,
	a.TipoAcordo,
	a.IdDevedor,
	a.IdTitulo,
	a.Plano,
	a.NumeroParcela,
	a.Valor,
	a.Referencia,
	a.Proposta,
	a.DataAprovacaoProposta,
	a.StatusAcordo,
	a.DataCancelamento,
	a.IdOrigemAcordo
From #Acordos a
inner join itau.Base360 b on b.Data = Convert(date, a.DataInclusao)
							 and b.IdDevedor = a.IdDevedor
							 and b.IdTitulo = a.IdTitulo
Where 
	a.DataInclusao >= @DataRef
	and Not exists (Select 1
					From dbDataDwItau.itau.Acordos360 b
					Where 
						a.IdBase = b.IdBase
						and a.IdAcordo = b.IdAcordo
						and a.NumeroParcela = b.NumeroParcela);

Set @LinhasInseridas = @@RowCount;

--- | Alterados: qualquer acordo já gravado, de qualquer dia

Update a
Set a.Proposta = b.Proposta,
	a.DataAprovacaoProposta = b.DataAprovacaoProposta,
	a.StatusAcordo = b.StatusAcordo,
	a.DataCancelamento = b.DataCancelamento,
	a.IdOrigemAcordo = b.IdOrigemAcordo,
	a.DataAtualizacao = Getdate()
From dbDataDwItau.itau.Acordos360 a With(nolock)
Inner join #Acordos b With(nolock) on a.IdBase = b.IdBase
									  and a.IdAcordo = b.IdAcordo
									  and a.NumeroParcela = b.NumeroParcela
Where
    Exists (Select a.Proposta, a.DataAprovacaoProposta, a.StatusAcordo, a.DataCancelamento, a.IdOrigemAcordo
            Except
            Select b.Proposta, b.DataAprovacaoProposta, b.StatusAcordo, b.DataCancelamento, b.IdOrigemAcordo)

Set @LinhasAtualizadas = @@RowCount;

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
    @NomeTabelaOrigem = 'misitau.dbo.Acordos',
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