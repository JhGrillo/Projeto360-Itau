/****** Object:  StoredProcedure [dbo].[ProcEventosInformacoesComplementares]    Script Date: 14/12/2026 15:02:46 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [dbo].[ProcEventosInformacoesComplementares] 
    @DataReprocessamento datetime2(3) = null  /* opcional: força releitura a partir desta data */
as 

------------------------------> Descrição da procedure

/*
	Padrão de escrita: PascalCase
    Nome: ProcEventosInformacoesComplementares
    Origem: cli.EventosInformacoesComplementares
    Destino: dbo.EventosInformacoesComplementares
    Estratégia: Incremental: novos por chave (> UltimoId) + alterados por DataAtualizacao (>= watermark - margem), upsert
	DataCriação: 06/10/2026
	Criado por: Leonardo Matheus Talarico
	DataAtualização:
	Atualizado por:

	Descrição atualização: (Data, Atualizado por, Descrição, git)

*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.EventosInformacoesComplementares',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @Agora datetime2(3) = log.FnDataHoraAtual(),
        @UltimoId bigint,
        @NovoUltimoId bigint,
        @IdOrfaoMin bigint,
        @UltimaData datetime2(3),
        @NovaUltimaData datetime2(3),
        @DataInicioCarga date,
        @DiasReprocessamento smallint,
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

------------------------------> Leitura do controle de carga

Set @Etapa = 'Leitura do controle de carga';

Select
    @UltimoId = Isnull(UltimoId, 0),
    @UltimaData = Coalesce(@DataReprocessamento, Dateadd(minute, -MargemMinutos, UltimaDataAtualizacao), DataInicioCarga),
    @DataInicioCarga = DataInicioCarga,
    @DiasReprocessamento = DiasReprocessamento
From etl.ControleCarga
Where
    NomeTabela = @NomeTabela;

If @@Rowcount = 0
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

/* Destino vazio (primeira carga, truncate manual ou expurgo) => recomeça do zero */
If Not exists (Select 1 From dbo.EventosInformacoesComplementares)
Begin
    Set @UltimoId = 0;
    Set @UltimaData = Coalesce(@DataReprocessamento, @DataInicioCarga);
End;

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

If Object_id('Tempdb..#EventosInformacoesComplementares') Is not null Drop table #EventosInformacoesComplementares;
Create table #EventosInformacoesComplementares (
	IdEvento int,
	IdOrigemLigacao char(1)
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Registros novos (chave maior que a última carregada)
Insert into #EventosInformacoesComplementares (
												IdEvento,
												IdOrigemLigacao
											   )
Select
	IdEvento,
	IdOrigemLigacao
From misitau.cli.EventosInformacoesComplementares a
Where
	IdEvento >= @UltimoId

Set @LinhasOrigem = @@RowCount;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgEventosInformacoesComplementares on #EventosInformacoesComplementares (IdEvento);

------------------------------> Tratamento de orfaos (FK)

Set @Etapa = 'Tratamento de orfaos';

/* Registros cujo pai ainda não está no destino ficam para a próxima execução (watermark recua até eles) */
Select 
    @IdOrfaoMin = Min(s.IdEvento)
From #EventosInformacoesComplementares s
Where
    (s.IdEvento is not null 
    and Not exists (Select 1 
                    From dbo.Eventos p 
                    Where 
                        p.IdEvento = s.IdEvento));

If @IdOrfaoMin is not null
Begin
    Delete s
    From #EventosInformacoesComplementares s
    Where
        (s.IdEvento is not null 
        and Not exists (Select 1 
                        From dbo.Eventos p 
                        Where 
                            p.IdEvento = s.IdEvento));

    Set @LinhasDescartadas = @@Rowcount;
End;

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Select 
    @NovoUltimoId = Max(IdEvento) 
From #EventosInformacoesComplementares;

If @IdOrfaoMin is not null and @IdOrfaoMin - 1 < Isnull(@NovoUltimoId, @IdOrfaoMin)
    Set @NovoUltimoId = @IdOrfaoMin - 1;

Set @NovaUltimaData = Getdate()

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update a
Set a.IdOrigemLigacao = b.IdOrigemLigacao
From dbo.EventosInformacoesComplementares a
Inner join #EventosInformacoesComplementares b on a.IdEvento = b.IdEvento
Where
    Exists (Select a.IdOrigemLigacao
            Except
            Select b.IdOrigemLigacao);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into misitau.dbo.EventosInformacoesComplementares (
														  IdEvento,
														  IdOrigemLigacao
														  )

Select
	IdEvento,
	IdOrigemLigacao
From #EventosInformacoesComplementares a With(nolock)
Where
	Not exists (Select 1
				From misitau.dbo.EventosInformacoesComplementares b With(nolock)
				Where
					a.IdEvento = b.IdEvento);

Set @LinhasInseridas = @@RowCount;

--- | Atualiza controle de carga na mesma transação (dado e watermark andam juntos)

Update etl.ControleCarga
Set UltimoId = Case 
                when @NovoUltimoId > @UltimoId then @NovoUltimoId 
                else @UltimoId 
               end,
    UltimaDataAtualizacao = Case 
                                when @NovaUltimaData > Isnull(UltimaDataAtualizacao, '19000101') then @NovaUltimaData 
                                else UltimaDataAtualizacao 
                            end,
    DataUltimaCarga = log.FnDataHoraAtual(),
    IdUltimaExecucao = @IdExecucao
Where
    NomeTabela = @NomeTabela;

Commit Transaction;

------------------------------> Controles de log

Set @Etapa = 'Controles de log';

/* Grava volumetria controles de log */
Exec log.ProcControles
    @TipoLog = 'Volumetria',
    @IdExecucao = @IdExecucao,
    @NomeTabelaOrigem = 'cli.TitulosInformacoesComplementares',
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

    /* Propaga o erro: o Job/orquestrador precisa saber que falhou */
    Throw;

End Catch;