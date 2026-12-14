USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [log].[ProcControles]    Script Date: 14/12/2026 14:44:47 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

------------------------------> Procedure de controle de logs

/*
    Mesma assinatura da versão misitau (as chamadas antigas continuam funcionando), com:
    - @DataHoraInicio / @DataHoraFim opcionais (default = agora, horário local)
    - @LinhasDescartadas (órfãos)
    - LinhasTotaisDestino calculado pelo total real da tabela quando não informado
    - Else if + Throw para TipoLog inválido
*/
ALTER   procedure [log].[ProcControles]
    @TipoLog varchar(20),
    @NomeProcedure varchar(128) = null,
    @DataHoraInicio datetime2(3) = null,
    @DataHoraFim datetime2(3) = null,
    @StatusExecucao varchar(20) = null,
    @NomeTabelaOrigem varchar(128) = null,
    @NomeTabelaDestino varchar(128) = null,
    @LinhasOrigem int = null,
    @LinhasInseridas int = null,
    @LinhasAtualizadas int = null,
    @LinhasDescartadas int = null,
    @LinhasTotaisDestino bigint = null,
    @MensagemErro varchar(max) = null,
    @NumeroErro int = null,
    @LinhaErro int = null,
    @EtapaErro varchar(100) = null,
    @IdTabelaExpurgo int = null,
    @NomeTabela varchar(128) = null,
    @IdExecucao int = null Output
as
Begin

    Set Nocount On;

    Declare @Agora datetime2(3) = Getdate();

    /* Captura execuções */
    If @TipoLog = 'Execucao'
    Begin

        Insert into log.ControleExecucoes (
                                            NomeProcedure, 
                                            DataHoraInicio, 
                                            StatusExecucao
                                            )
        Values (@NomeProcedure, Isnull(@DataHoraInicio, @Agora), Isnull(@StatusExecucao, 'Executando'));

        Set @IdExecucao = Scope_identity();

    End

    /* Captura volumetria de tabelas */
    Else If @TipoLog = 'Volumetria'
    Begin

        If @LinhasTotaisDestino is null and @NomeTabelaDestino is not null
            Select 
                @LinhasTotaisDestino = Sum(p.rows)
            From sys.partitions p
            Where
                p.object_id = Object_id(@NomeTabelaDestino)
                and p.index_id in (0, 1);

        Insert into log.ControleVolumes (
                                            IdExecucao, 
                                            NomeTabelaOrigem, 
                                            NomeTabelaDestino, 
                                            LinhasOrigem, 
                                            LinhasInseridas, 
                                            LinhasAtualizadas, 
                                            LinhasDescartadas, 
                                            LinhasTotaisDestino, 
                                            DataExecucao
                                        )
        Values (
            @IdExecucao,
            @NomeTabelaOrigem,
            @NomeTabelaDestino,
            Isnull(@LinhasOrigem, 0),
            Isnull(@LinhasInseridas, 0),
            Isnull(@LinhasAtualizadas, 0),
            Isnull(@LinhasDescartadas, 0),
            Isnull(@LinhasTotaisDestino, 0),
            @Agora
        );

    End

    /* Captura erros de execuções */
    Else If @TipoLog = 'Erro'
    Begin

        Insert into log.ControleErros (
                                        IdExecucao, 
                                        NomeProcedure, 
                                        DataErro, 
                                        MensagemErro, 
                                        NumeroErro, 
                                        LinhaErro, 
                                        EtapaErro
                                    )
        Values (@IdExecucao, @NomeProcedure, @Agora, @MensagemErro, @NumeroErro, @LinhaErro, @EtapaErro);

    End

    /* Captura atualização de execução */
    Else If @TipoLog = 'Atualizacao'
    Begin

        Update log.ControleExecucoes
        Set DataHoraFim = Isnull(@DataHoraFim, @Agora),
            StatusExecucao = @StatusExecucao,
            TempoExecucaoSegundos = Datediff(millisecond, DataHoraInicio, Isnull(@DataHoraFim, @Agora)) / 1000.0
        Where
            IdExecucao = @IdExecucao;

    End

    /* Captura execuções de expurgo */
    Else If @TipoLog = 'Expurgo'
    Begin

        Insert into log.ControleExpurgo (
                                        IdTabelaExpurgo, 
                                        NomeTabela, 
                                        DataExecucao
                                        )
        Values (@IdTabelaExpurgo, @NomeTabela, @Agora);

    End

    Else
        Throw 50000, 'TipoLog inválido em log.ProcControles.', 1;

End;