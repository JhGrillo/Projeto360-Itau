USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcExecutarCargas]    Script Date: 14/12/2026 14:40:28 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   procedure [itau].[ProcExecutarCargas]
    @OrdemInicial smallint = 0,         /* permite rodar só um trecho da cadeia */
    @OrdemFinal smallint = 32767,
    @IgnorarFrequencia bit = 0,         /* 1 = roda tudo agora, independente de FrequenciaMinutos */
    @ToleranciaMinutos smallint = 2     /* folga para o ciclo do Job não "escorregar" (ex.: 60 min virar 65) */
as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcExecutarCargas
    Descrição: executa as procedures cadastradas em etl.ControleCarga (Ativo = 1) por OrdemExecucao.
               Cada tabela tem sua FrequenciaMinutos: só roda se a última carga com sucesso (DataUltimaCarga)
               for mais antiga que a frequência. Uma carga com erro não grava DataUltimaCarga, então é
               tentada de novo no próximo ciclo do Job.
               Cada procedure registra seu próprio log; aqui só se consolida quem falhou.
    DataCriação: 17/11/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização:
    Atualizado por:

    Descrição atualização: (Data, Atualizado por, Descrição, git)

    Job do 360 (SQL Agent, a partir das 08h, depois da carga do mispan):
        Passo 1: Exec pan.ProcExecutarCargas;
        Passo 2: Exec pan.ProcControleExpurgo;
    A ordem de execução (Base360 primeiro) vem de etl.ControleCarga.OrdemExecucao.
    A frequência real de cada tabela vem de etl.ControleCarga.FrequenciaMinutos.
*/

Set Nocount On;

Declare @NomeProcedure varchar(128),
        @Agora datetime2(3) = Getdate(),
        @Sql nvarchar(300),
        @Falhas int = 0,
        @ListaFalhas nvarchar(2000) = N'',
        @Mensagem nvarchar(2048);

/* Static: a lista é fechada no início, mesmo com DataUltimaCarga mudando durante o ciclo */
Declare Cargas cursor local static read_only for
    Select 
        NomeProcedure
    From etl.ControleCarga
    Where
        Ativo = 1
        and OrdemExecucao between @OrdemInicial and @OrdemFinal
        and (@IgnorarFrequencia = 1
             or DataUltimaCarga is null
             or Dateadd(minute, FrequenciaMinutos - @ToleranciaMinutos, DataUltimaCarga) <= @Agora)
    Order by
        OrdemExecucao,
        NomeTabela;

Open Cargas;
Fetch next from Cargas into @NomeProcedure;

While @@Fetch_status = 0
Begin

    Begin Try

        Set @Sql = N'Exec ' + Quotename(Parsename(@NomeProcedure, 2)) + N'.' + Quotename(Parsename(@NomeProcedure, 1)) + N';';
        Exec sp_executesql @Sql;

    End Try
    Begin Catch

        /* O erro já foi gravado em log.ControleErros pela própria procedure */
        Set @Falhas += 1;
        Set @ListaFalhas = Left(@ListaFalhas + @NomeProcedure + N'; ', 2000);

    End Catch;

    Fetch next from Cargas into @NomeProcedure;

End;

Close Cargas;
Deallocate Cargas;

If @Falhas > 0
Begin
    Set @Mensagem = Concat(N'ProcExecutarCargas: ', @Falhas, N' carga(s) com erro: ', @ListaFalhas, N' Ver log.ControleErros.');
    Throw 50010, @Mensagem, 1;
End;
