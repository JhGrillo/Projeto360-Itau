USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcControleExpurgo]    Script Date: 14/12/2026 14:43:38 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   procedure [itau].[ProcControleExpurgo]
    @LoteLinhas int = 50000  /* apaga em lotes para não crescer o log de transações */
as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcControleExpurgo
    Descrição: aplica a retenção por MESES de etl.TabelasExpurgo, uma vez por dia por tabela (a partir da HoraExpurgo).
               Mantém (MesesRetencao - 1) meses fechados + o mês atual: com MesesRetencao = 4 em novembro ficam agosto, setembro,
               outubro e novembro até hoje (corte = 01/09). Apaga ColunaData < corte, em lotes, na ordem de OrdemExpurgo
               (filhas primeiro, Base360 por último).
               Pode rodar em qualquer job: só expurga uma vez por dia.
    DataCriação: 17/11/2026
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
        @Agora datetime2(3) = Getdate(),
        @IdTabelaExpurgo int,
        @NomeTabela varchar(128),
        @ColunaData varchar(128),
        @MesesRetencao tinyint,
        @DataCorte date,
        @Sql nvarchar(500),
        @Apagadas int,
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
Declare Tabelas cursor local static read_only for
    Select
        a.IdTabelaExpurgo,
        a.NomeTabela,
        a.ColunaData,
        a.MesesRetencao
    From etl.TabelasExpurgo a
    Where
        a.Ativo = 1
        and a.HoraExpurgo <= Convert(time(0), @Agora)
        and Not exists (Select 1
                        From log.ControleExpurgo b
                        Where
                            b.IdTabelaExpurgo = a.IdTabelaExpurgo
                            and b.DataExecucao >= Convert(date, @Agora))
    Order by
        a.OrdemExpurgo;

Open Tabelas;
Fetch next from Tabelas into @IdTabelaExpurgo, @NomeTabela, @ColunaData, @MesesRetencao;

While @@Fetch_status = 0
Begin

    Set @Etapa = Left('Expurgo ' + @NomeTabela, 100);

    If Object_id(@NomeTabela, 'U') is null
        Throw 50020, 'Tabela de expurgo não encontrada (use o formato schema.tabela).', 1;

    /* Primeiro dia do mês atual menos (MesesRetencao - 1) meses */
    Set @DataCorte = Dateadd(month, -(@MesesRetencao - 1), Datefromparts(Year(@Agora), Month(@Agora), 1));

    Set @Sql = N'Delete top (' + Convert(nvarchar(12), @LoteLinhas) + N') From '
             + Quotename(Parsename(@NomeTabela, 2)) + N'.' + Quotename(Parsename(@NomeTabela, 1))
             + N' Where ' + Quotename(@ColunaData) + N' < @DataCorte;';

    Set @Apagadas = 1;

    While @Apagadas > 0
    Begin

        Exec sp_executesql @Sql, N'@DataCorte date', @DataCorte = @DataCorte;

        Set @Apagadas = @@Rowcount;

    End;

    Exec log.ProcControles
        @TipoLog = 'Expurgo',
        @IdTabelaExpurgo = @IdTabelaExpurgo,
        @NomeTabela = @NomeTabela;

    Fetch next from Tabelas into @IdTabelaExpurgo, @NomeTabela, @ColunaData, @MesesRetencao;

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
