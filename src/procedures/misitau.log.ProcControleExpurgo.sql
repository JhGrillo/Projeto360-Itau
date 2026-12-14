/****** Object:  StoredProcedure [LOG].[ProcControleExpurgo]    Script Date: 14/12/2026 13:11:58 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   procedure [LOG].[ProcControleExpurgo] as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcControleExpurgo
    Descrição: trunca as tabelas de etl.TabelasExpurgo (cópias do dia) na HoraExpurgo cadastrada, uma vez por dia,
               e zera UltimoId, UltimaDataAtualizacao e DataUltimaCarga em etl.ControleCarga: a próxima carga recomeça do zero.
               Pode rodar em qualquer job (passo 1 do job de carga ou job próprio à meia-noite): só expurga uma vez por dia.
    DataCriação: 16/11/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização:
    Atualizado por:

    Descrição atualização: (Data, Atualizado por, Descrição, git)
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @Agora datetime2(3) = log.FnDataHoraAtual(),
        @IdTabelaExpurgo int,
        @NomeTabela varchar(128),
        @Sql nvarchar(400),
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

------------------------------> Controle de expurgo

Set @Etapa = 'Controle de expurgo';

/* Tabelas ativas, já no horário, que ainda não foram expurgadas hoje */
Declare Tabelas cursor local fast_forward for
    Select
        a.IdTabelaExpurgo,
        a.NomeTabela
    From etl.TabelasExpurgo a
    Where
        a.Ativo = 1
        and a.HoraExpurgo <= Convert(time(0), @Agora)
        and Not exists (Select 1
                        From log.ControleExpurgo b
                        Where
                            b.IdTabelaExpurgo = a.IdTabelaExpurgo
                            and b.DataExecucao >= Convert(date, @Agora));

Open Tabelas;
Fetch next from Tabelas into @IdTabelaExpurgo, @NomeTabela;

While @@Fetch_status = 0
Begin

    Set @Etapa = Left('Expurgo ' + @NomeTabela, 100);

    If Object_id(@NomeTabela, 'U') is null
        Throw 50020, 'Tabela de expurgo não encontrada (use o formato schema.tabela).', 1;

    Set @Sql = N'Truncate table ' + Quotename(Parsename(@NomeTabela, 2)) + N'.' + Quotename(Parsename(@NomeTabela, 1)) + N';';

    Begin Transaction;

        Exec sp_executesql @Sql;

        /* Zera o watermark: a próxima carga dessa tabela faz a carga inicial */
        Update etl.ControleCarga
        Set UltimoId = null,
            UltimaDataAtualizacao = null,
            DataUltimaCarga = null      /* força a recarga no próximo ciclo, sem esperar a frequência */
        Where
            NomeTabela = @NomeTabela;

        Exec log.ProcControles
            @TipoLog = 'Expurgo',
            @IdTabelaExpurgo = @IdTabelaExpurgo,
            @NomeTabela = @NomeTabela;

    Commit Transaction;

    Fetch next from Tabelas into @IdTabelaExpurgo, @NomeTabela;

End;

Close Tabelas;
Deallocate Tabelas;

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

    Exec log.ProcControles
        @TipoLog = 'Atualizacao',
        @IdExecucao = @IdExecucao,
        @StatusExecucao = 'Erro';

    Exec log.ProcControles
        @TipoLog = 'Erro',
        @IdExecucao = @IdExecucao,
        @NomeProcedure = @NomeProcedure,
        @MensagemErro = @MensagemErro,
        @NumeroErro = @NumeroErro,
        @LinhaErro = @LinhaErro,
        @EtapaErro = @Etapa;

    Throw;

End Catch;
