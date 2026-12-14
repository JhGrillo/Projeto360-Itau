/****** Object:  StoredProcedure [dbo].[ProcOrigemAcordos]    Script Date: 14/12/2026 11:57:58 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER procedure [dbo].[ProcOrigemAcordos] as 

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcOrigensAcordos
    Origem: dbo.Ocorrencias, dbo.Ligacoes
    Destino: dbo.OrigensAcordos
    Estratégia: Regra (depara acumulativo). A partir das ocorrências com IdAcordo captura a IdOrigemLigacao da
                ligação vinculada: insere acordos novos e preenche a origem de acordos que ainda estavam sem.
                Não sofre expurgo (Ocorrencias/Ligacoes são cópias do dia; aqui fica o histórico das origens).
	DataCriação: 07/08/2026
	Criado por: Leonardo Matheus Talarico
	DataAtualização: 
	Atualizado por: 

	Descrição atualização: (Data, Atualizado por, Descrição, git)

*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.OrigemAcordos',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @LinhasOrigem int = 0,
        @LinhasInseridas int = 0,
        @LinhasAtualizadas int = 0,
        @LinhasDescartadas int = 0,
        @MensagemErro varchar(max),
        @NumeroErro int,
        @LinhaErro int;

/* Inicia o controle de logs */
Exec misitau.[log].ProcControles
    @TipoLog = 'Execucao',
    @NomeProcedure = @NomeProcedure,
    @StatusExecucao = 'Executando',
    @IdExecucao = @IdExecucao Output;

Begin Try

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

Drop table if exists #OrigensAcordos;
Create table #OrigensAcordos (
    IdAcordo int,
    IdOrigemAcordo char(1)
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Um acordo = uma origem (Max trata acordo com várias ocorrências; ligação nula não conta)
Insert into #OrigensAcordos With(Tablock) (
                                            IdAcordo,
                                            IdOrigemAcordo
                                        )
Select
    o.IdAcordo,
    Max(l.IdOrigemLigacao)
From dbo.Ocorrencias o
Left join dbo.Ligacoes l on o.IdLigacao = l.IdLigacao
Where
    o.IdAcordo is not null
Group by
    o.IdAcordo;

Set @LinhasOrigem = @@Rowcount;

Create unique clustered index CxStgOrigensAcordos on #OrigensAcordos (IdAcordo);

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Preenche a origem de acordos que estavam sem (ligação só chegou depois)

Update d
Set d.IdOrigemAcordo = s.IdOrigemAcordo
From dbo.OrigemAcordos d
Inner join #OrigensAcordos s on s.IdAcordo = d.IdAcordo
Where
    d.IdOrigemAcordo is null
    and s.IdOrigemAcordo is not null;

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere acordos novos

Insert into dbo.OrigemAcordos (
                                IdAcordo,
                                IdOrigemAcordo
                            )
Select
    s.IdAcordo,
    s.IdOrigemAcordo
From #OrigensAcordos s
Where
    Not exists (Select 1
                From dbo.OrigemAcordos d
                Where
                    d.IdAcordo = s.IdAcordo);

Set @LinhasInseridas = @@Rowcount;

--- | Atualiza controle de carga na mesma transação

Update etl.ControleCarga
Set DataUltimaCarga = log.FnDataHoraAtual(),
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
    @NomeTabelaOrigem = 'dbo.Ocorrencias + dbo.Ligacoes',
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