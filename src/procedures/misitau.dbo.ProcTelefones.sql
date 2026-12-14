/****** Object:  StoredProcedure [dbo].[ProcTelefones]    Script Date: 14/12/2026 13:09:15 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [dbo].[ProcTelefones] as 

------------------------------> Descrição da procedure

/*
	Padrão de escrita: PascalCase
    Nome: ProcTelefones
    Origem: cob.Telefones
    Destino: dbo.Telefones
    Estratégia: Snapshot. Só os telefones dos devedores em dbo.Parcelas.
                A cada execução monta o conjunto esperado em #Telefones e sincroniza dbo.Telefones na mesma transação:
                atualiza o que mudou, insere o que entrou e remove o que saiu (devedor sem parcela aberta).
	DataCriação: 27/07/2026
	Criado por: Leonardo Matheus Talarico
	DataAtualização: 02/10/2026
	Atualizado por: Leonardo Matheus Talarico

	Descrição atualização: (Data, Atualizado por, Descrição, git)

	03/08/2026 Leonardo Matheus Talarico: Exclusão em algumas colunas na tabela de Telefones,
	por conta de sua alta demanda de servidor, fazendo com que o processo de mapeamento de indíces
	apresente erro. 

	04/08/2026 Leonardo Matheus Talarico: Foi alterado a forma que captura dados, agora se baseia nas datas da penultima execução da dbo.Telefones para seguir a mesma regra
	consultando diretamente na origem, agora a procedure é mais escalavel.

	02/10/2026 Leonardo Matheus Talarico: Foi adicionado dentro do codigo um trecho que verificará a média da volumetria das últimas atualizações e
    também a máxima volumetria dos ultimos 3 meses diariamente. Caso a quantidade de Linhas atualizadas e inseridas na tabela final for maior que
    as atualizações recentes e também maior que 75% do que a média histórica, é lido somente 10% da tabela de destino e é recalculado a distribuição
    dos dados ao atualizar as métricas do otimizador de consultas
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.Telefones',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @LinhasOrigem int = 0,
        @LinhasInseridas int = 0,
        @LinhasAtualizadas int = 0,
        @LinhasRemovidas int = 0,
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

Drop table if exists #IdsDevedores;
Create table #IdsDevedores (
    IdDevedor int not null
);

Drop table if exists #Telefones;
Create table #Telefones (
    IdTelefone int,
    IdDevedor int,
    IdOrigem tinyint,
    IdQualificacao tinyint,
    IdPropriedade tinyint,
    DDD char(2),
    Numero char(9),
    Pontuacao decimal(4, 2),
    DataInclusao datetime,
    DataAtualizacao datetime
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Devedores com parcela aberta (dados já carregados no destino, sem consultar a origem)

Insert into #IdsDevedores With(Tablock) (IdDevedor)
Select Distinct 
    t.IdDevedor
From dbo.Parcelas p
Inner join dbo.Titulos t on t.IdTitulo = p.IdTitulo;

/* Parcelas vazia (expurgo ainda não recarregado ou falha na carga): não sincroniza, para não apagar os telefones */
If Not exists (Select 1 From #IdsDevedores)
    Throw 50005, 'Nenhuma parcela aberta em dbo.Parcelas: carga de telefones adiada.', 1;

Create unique clustered index CxIdsDevedores on #IdsDevedores (IdDevedor);

--- | Telefones desses devedores na origem
Insert into #Telefones With(Tablock) (
                                        IdTelefone,
                                        IdDevedor,
                                        IdOrigem,
                                        IdQualificacao,
                                        IdPropriedade,
                                        DDD,
                                        Numero,
                                        Pontuacao,
                                        DataInclusao,
                                        DataAtualizacao
                                    )
Select
    a.IdTelefone,
    a.IdDevedor,
    a.IdOrigem,
    a.IdQualificacao,
    a.IdPropriedade,
    a.DDD,
    a.Numero,
    a.Pontuacao,
    a.DataInclusao,
    a.DataAtualizacao
From cob.Telefones a
Where
    Exists (Select 1 
            From #IdsDevedores i 
            Where 
                i.IdDevedor = a.IdDevedor);

Set @LinhasOrigem = @@Rowcount;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgTelefones on #Telefones (IdTelefone);

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.IdDevedor = s.IdDevedor,
    d.IdOrigem = s.IdOrigem,
    d.IdQualificacao = s.IdQualificacao,
    d.IdPropriedade = s.IdPropriedade,
    d.DDD = s.DDD,
    d.Numero = s.Numero,
    d.Pontuacao = s.Pontuacao,
    d.DataInclusao = s.DataInclusao,
    d.DataAtualizacao = s.DataAtualizacao
From dbo.Telefones d
Inner join #Telefones s on s.IdTelefone = d.IdTelefone
Where
    Exists (Select s.IdDevedor, s.IdOrigem, s.IdQualificacao, s.IdPropriedade, s.DDD, s.Numero, s.Pontuacao, s.DataInclusao, s.DataAtualizacao
            Except
            Select d.IdDevedor, d.IdOrigem, d.IdQualificacao, d.IdPropriedade, d.DDD, d.Numero, d.Pontuacao, d.DataInclusao, d.DataAtualizacao);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere telefones novos

Insert into misitau.dbo.Telefones (
								   IdTelefone,
								   IdDevedor,
								   IdOrigem,
								   IdQualificacao,
								   IdPropriedade,
								   DDD,
								   Numero,
								   Pontuacao,
								   DataInclusao,
								   DataAtualizacao
								   )
Select
	IdTelefone,
	IdDevedor,
	IdOrigem,
	IdQualificacao,
	IdPropriedade,
	DDD,
	Numero,
	Pontuacao,
	DataInclusao,
	DataAtualizacao
From
	#Telefones a
Where
	not exists (Select 1
				From misitau.dbo.Telefones b
				Where 
					a.IdTelefone = b.IdTelefone);

Set @LinhasInseridas = @@RowCount;

--- | Remove telefones que saíram do conjunto (devedor sem parcela aberta ou telefone excluído na origem)

Delete d
From dbo.Telefones d
Where
    Not exists (Select 1 
                From #Telefones s 
                Where 
                    s.IdTelefone = d.IdTelefone);

Set @LinhasRemovidas = @@Rowcount;

--- | Atualiza controle de carga na mesma transação

Update etl.ControleCarga
Set DataUltimaCarga = log.FnDataHoraAtual(),
    IdUltimaExecucao = @IdExecucao
Where
    NomeTabela = @NomeTabela;

Commit Transaction;

------------------------------> Atualizacao de estatisticas

Set @Etapa = 'Atualizacao de estatisticas';

/* Atualiza quando a modificação acumulada desde a última atualização passa de 10% das linhas */
If Exists (Select 1
           From sys.stats a
           Cross apply sys.dm_db_stats_properties(a.object_id, a.stats_id) b
           Where
               a.object_id = Object_id(@NomeTabela)
               and b.modification_counter >= b.rows * 0.10)
    Update statistics dbo.Telefones With sample 10 percent;

------------------------------> Controles de log

Set @Etapa = 'Controles de log';

/* Grava volumetria controles de log (LinhasDescartadas registra os telefones removidos do conjunto) */
Exec log.ProcControles
    @TipoLog = 'Volumetria',
    @IdExecucao = @IdExecucao,
    @NomeTabelaOrigem = 'cob.Telefones',
    @NomeTabelaDestino = @NomeTabela,
    @LinhasOrigem = @LinhasOrigem,
    @LinhasInseridas = @LinhasInseridas,
    @LinhasAtualizadas = @LinhasAtualizadas,
    @LinhasDescartadas = @LinhasRemovidas;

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