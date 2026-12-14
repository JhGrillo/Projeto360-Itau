USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [log].[ProcControleExpurgo]    Script Date: 14/12/2026 14:44:20 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

ALTER   procedure [log].[ProcControleExpurgo] as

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

Exec log.ProcControles
    @TipoLog = 'Execucao',
    @NomeProcedure = @NomeProcedure,
    @StatusExecucao = 'Executando',
    @IdExecucao = @IdExecucao Output;

Begin Try

Set @Etapa = 'Controle de expurgo';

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

        Update etl.ControleCarga
        Set UltimoId = null,
            UltimaDataAtualizacao = null,
            DataUltimaCarga = null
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
