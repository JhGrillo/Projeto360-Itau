/****** Object:  StoredProcedure [dbo].[ProcManutencaoIndices]    Script Date: 14/12/2026 15:03:24 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

------------------------------> Procedure de manutenção de índices

/****** Object:  StoredProcedure [dbo].[ProcManutencaoIndices] ******/
ALTER   procedure [dbo].[ProcManutencaoIndices]
    @FragmentacaoReorganize decimal(5, 2) = 5.0,
    @FragmentacaoRebuild decimal(5, 2) = 30.0,
    @PaginasMinimas int = 1000,                  /* ignora índices pequenos (< ~8MB) */
    @PercentualModificacaoEstatistica decimal(5, 2) = 5.0
as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcManutencaoIndices
    Descrição: reorganiza ou reconstrói índices fragmentados e atualiza estatísticas com muita modificação.
               Roda em job próprio, fora da janela das cargas (as cópias do dia são truncadas e quase não fragmentam;
               o foco são as tabelas de histórico: Devedores, Titulos, TitulosInformacoesComplementares, Usuarios).
    DataCriação: 16/11/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização:
    Atualizado por:

    Descrição atualização: (Data, Atualizado por, Descrição, git)
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @Online bit = Case when Serverproperty('EngineEdition') in (3, 5, 8) then 1 else 0 end, /* Enterprise/Developer, Azure SQL DB, MI */
        @SchemaTabela sysname,
        @NomeTabela sysname,
        @NomeIndex sysname,
        @NomeEstatistica sysname,
        @Fragmentacao decimal(5, 2),
        @Sql nvarchar(max),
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

------------------------------> Manutencao de indices

Set @Etapa = 'Manutencao de indices';

Declare Indices cursor local fast_forward for
    Select
        b.name,
        a.name,
        c.name,
        d.avg_fragmentation_in_percent
    From sys.tables a
    Inner join sys.schemas b on b.schema_id = a.schema_id
    Inner join sys.indexes c on c.object_id = a.object_id
    Cross apply sys.dm_db_index_physical_stats(Db_id(), a.object_id, c.index_id, null, 'LIMITED') d
    Where
        a.is_ms_shipped = 0
        and c.index_id > 0
        and c.is_disabled = 0
        and d.alloc_unit_type_desc = 'IN_ROW_DATA'
        and d.avg_fragmentation_in_percent >= 5
        and d.page_count > @PaginasMinimas;

Open Indices;
Fetch next from Indices into @SchemaTabela, @NomeTabela, @NomeIndex, @Fragmentacao;

While @@Fetch_status = 0
Begin

    Set @Sql = N'Alter index ' + Quotename(@NomeIndex) + N' on ' + Quotename(@SchemaTabela) + N'.' + Quotename(@NomeTabela)
             + Case
                   when @Fragmentacao >= @FragmentacaoRebuild
                       then N' Rebuild With (Online = ' + Case when @Online = 1 then N'On' else N'Off' end + N', Sort_in_tempdb = On);'
                   else N' Reorganize;'
               end;

    Exec sp_executesql @Sql;

    Fetch next from Indices into @SchemaTabela, @NomeTabela, @NomeIndex, @Fragmentacao;

End;

Close Indices;
Deallocate Indices;

------------------------------> Atualizacao de estatisticas

Set @Etapa = 'Atualizacao de estatisticas';

/* Rebuild já atualiza a estatística do índice; aqui pegamos o restante com muita modificação */
Declare Estatisticas cursor local fast_forward for
    Select
        c.name,
        b.name,
        a.name
    From sys.stats a
    Inner join sys.tables b on b.object_id = a.object_id
    Inner join sys.schemas c on c.schema_id = b.schema_id
    Cross apply sys.dm_db_stats_properties(a.object_id, a.stats_id) d
    Where
        b.is_ms_shipped = 0
        and b.type = 'U'
        and Lower(c.name) <> N'itau'
        and Object_id(Quotename(c.name) + N'.' + Quotename(b.name)) is not null
        and Permissions(b.object_id) & 2 = 2
        and d.modification_counter > 0
        and d.modification_counter * 100.0 / Nullif(d.rows, 0) >= @PercentualModificacaoEstatistica;

Open Estatisticas;
Fetch next from Estatisticas into @SchemaTabela, @NomeTabela, @NomeEstatistica;

While @@Fetch_status = 0
Begin

    Set @Sql = N'Update statistics ' + Quotename(@SchemaTabela) + N'.' + Quotename(@NomeTabela) + N' ' + Quotename(@NomeEstatistica) + N';';
    Exec sp_executesql @Sql;

    Fetch next from Estatisticas into @SchemaTabela, @NomeTabela, @NomeEstatistica;

End;

Close Estatisticas;
Deallocate Estatisticas;

/* Finaliza execução controles de log concluido */
Exec log.ProcControles
    @TipoLog = 'Atualizacao',
    @IdExecucao = @IdExecucao,
    @StatusExecucao = 'Concluida';

End Try
Begin Catch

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