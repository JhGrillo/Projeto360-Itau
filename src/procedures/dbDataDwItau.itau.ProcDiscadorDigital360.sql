USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcDiscadorDigital360]    Script Date: 14/12/2026 14:49:39 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [itau].[ProcDiscadorDigital360] 
	@DataReprocessamento date = null  /* opcional: reprocessa uma data específica */
as 

----------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
	Nome: ProcDiscadorDigital360
	Origem: [172.17.1.115].dbDataDigital.digital.CallDataAD
	Destino: itau.DiscadorDigital360
	Estratégia: Incremental do dia (dedup por IdBase + Chave/CallId), ligado à foto do dia por CodigoReferencia + CnpjCpf.
				CPF completado com zeros até 14 posições.
    DataCriação: 07/08/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização:
    Atualizado por:

    Descrição atualização: (Data, Atualizado por, Descrição, git)

	31/08/2026 Leonardo Matheus Talarico: Foi alterado a forma como as linhas origens são contabilizadas. Agora ela é contabilizada no momento em que
	as informações de base e discagens são cruzadas e consideramos apenas as linhas que ainda não estão na tabela de destino. 

*/

----------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.DiscadorDigital360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DataRef date = Coalesce(@DataReprocessamento, Convert(date, Getdate())),
        @Clientes varchar(200),
        @Sql nvarchar(max),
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

------------------------------> Validações

Set @Etapa = 'Validacoes';

If not exists (Select 1 From etl.ControleCarga Where NomeTabela = @NomeTabela)
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

/* As tabelas filhas dependem do IdBase: sem a foto do dia (pan.ProcBase360) não há o que ligar */
If not exists (Select 1 From itau.Base360 Where Data = @DataRef)
    Throw 50006, 'itau.Base360 sem foto do dia: execute itau.ProcBase360 antes.', 1;

------------------------------> Criação de tabelas

Set @Etapa = 'Criacao das tabelas temporarias';

--- | Base

If Object_id('Tempdb..#Base') Is not null Drop table #Base;
Create table #Base (
	IdBase int,
	Data datetime,
	CodigoReferencia smallint,
	IdDevedor int,
	CnpjCpf varchar(14),
	IdTitulo int,
	NumeroContrato varchar(32)
);

--- | Discador digital

If Object_id('Tempdb..#DiscadorDigital') Is not null Drop table #DiscadorDigital;
Create table #DiscadorDigital (
	Data datetime,
	CodigoReferencia smallint,
	CnpjCpf varchar(14),
	NumeroContrato varchar(20),
	DDD char(2),
	Numero char(9),
	Origem varchar(20),
	Classificacao varchar(32),
	MotivoFinalizacao varchar(256),
	Referencia varchar(32),
	Campanha varchar(56),
	DuracaoChamada int,
	Chave varchar(256)
);

--- | Discador final

If Object_id('Tempdb..#DiscadorDigitalFinal') Is not null Drop table #DiscadorDigitalFinal;
Create table #DiscadorDigitalFinal (
	IdBase int,
	Data datetime,
	CodigoReferencia smallint,
	IdDevedor int,
	IdTitulo int,
	DDD char(2),
	Numero char(9),
	Origem varchar(20),
	Classificacao varchar(32),
	MotivoFinalizacao varchar(256),
	Referencia varchar(32),
	Campanha varchar(56),
	DuracaoChamada int,
	Chave varchar(256)
);

------------------------------> Insere dados em tabelas

--- | Base

Insert into #Base
Select
	IdBase,
	Data,
	CodigoReferencia,
	IdDevedor,
	CnpjCpf,
	IdTitulo,
	NumeroContrato
From itau.Base360 With(nolock)
Where
	Data >= @DataRef;

--- | Discador digital

Set @Sql = N'
Insert into #DiscadorDigital (
				Data,
				CodigoReferencia,
				CnpjCpf,
				NumeroContrato,
				DDD,
				Numero,
				Origem,
				Classificacao,
				MotivoFinalizacao,
				Referencia,
				Campanha,
				DuracaoChamada,
				Chave
					)
Select
	*
From OpenQuery([srv-mis],''
Select
	Data,
	Cliente,
	Right(''''0000000'''' + CpfCnpj,14),
	Contrato,
	Left(TelefoneDiscado,2) as DDD,
	Right(TelefoneDiscado,9) as Numero,
	Origem,
	Classificacao,
	Case
		when Tabulacao = '''''''' then null
		else Tabulacao
	end as MotivoFinalizacao,
	Case
		when Cobrador = '''''''' then null
		else Cobrador
	end as Referencia,
	Campanha,
	DuracaoChamada,
	CallId
From dbDataDigital.digital.CallDataAD With(nolock)
Where
	Data >= ''''' + Convert(nvarchar, @DataRef) + N'''''
	and Cliente in (771,777,779,799);'')';

Exec sp_executesql @SQL;

--- | Discador digital final

Insert into #DiscadorDigitalFinal (
								IdBase,
								Data,
								IdDevedor,
								IdTitulo,
								DDD,
								Numero,
								Origem,
								Classificacao,
								MotivoFinalizacao,
								Referencia,
								Campanha,
								DuracaoChamada,
								Chave
								)
Select
	b.IdBase,
	a.Data,
	b.IdDevedor,
	b.IdTitulo,
	a.DDD,
	a.Numero,
	a.Origem,
	a.Classificacao,
	a.MotivoFinalizacao,
	a.Referencia,
	a.Campanha,
	Convert(float,a.DuracaoChamada) / 86400 as DuracaoChamada,
	Chave
From #DiscadorDigital a
Inner join #Base b on a.CodigoReferencia = b.CodigoReferencia
					  and a.CnpjCpf = b.CnpjCpf
Where
	Not exists (Select 1
				From
					dbDataDwItau.itau.DiscadorDigital360 c With(nolock)
				Where
					b.IdDevedor = c.IdDevedor
					and b.IdTitulo = c.IdTitulo
					and a.Data = c.Data);

Set @LinhasOrigem = @@RowCount;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

/* Disparos sem título/devedor na foto do dia (CodigoReferencia + CnpjCpf) não geram IdBase */
Select
    @LinhasDescartadas = Count(*)
From #DiscadorDigital a
Where
    Not exists (Select 1
                From itau.Base360 b
                Where
                    b.Data = @DataRef
                    and b.CodigoReferencia = a.CodigoReferencia
                    and b.CnpjCpf = a.CnpjCpf);

Begin Transaction;

Insert into dbDataDwItau.itau.DiscadorDigital360 (
												IdBase,
												Data,
												IdDevedor,
												IdTitulo,
												DDD,
												Numero,
												Origem,
												Classificacao,
												MotivoFinalizacao,
												Referencia,
												Campanha,
												DuracaoChamada,
												Chave
												)
Select
	IdBase,
	Data,
	IdDevedor,
	IdTitulo,
	DDD,
	Numero,
	Origem,
	Classificacao,
	MotivoFinalizacao,
	Referencia,
	Campanha,
	DuracaoChamada,
	Chave
From #DiscadorDigitalFinal a
Where
	Not exists (Select 1
				From dbDataDwItau.itau.DiscadorDigital360 b With(nolock)
				Where
					a.IdDevedor = b.IdDevedor
					and a.IdTitulo = b.IdTitulo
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
    @NomeTabelaOrigem = '[srv-mis].dbDataDigital.digital.CallDataAD',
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