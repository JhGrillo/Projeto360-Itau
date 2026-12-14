/****** Object:  StoredProcedure [dbo].[ProcMailing]    Script Date: 14/12/2026 15:03:06 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER Procedure [dbo].[ProcMailing] as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcMailing
    Origem: log.Mailing (time de projetos), cob.Parcelas, cob.Titulos, oco.Ocorrencias, cli.PromessaPagamento
    Destino: dbo.Mailing
    Estratégia: Cópia do dia (CargaDoDia = 1) com regra de estado. O time de projetos gera o mailing do dia seguinte às 21h30
                em log.Mailing; às 22h dbo.Mailing é expurgada (etl.TabelasExpurgo) e a primeira carga da manhã copia essa versão.
                Insere os devedores novos do mailing e marca IdRetirada:
                    1 = devolução ou bloqueio | 2 = saiu do mailing de origem (só antes de @HoraLimiteExclusao h)
                A partir de @HoraCorte h a procedure não carrega nada: dbo.Mailing recém-expurgada não pode receber o mailing do dia seguinte.
                Tudo em uma transação, junto com etl.ControleCarga.
    DataCriação: 03/08/2026
    Criado por: Leonardo Matheus Talarico
    DataAtualização: 24/08/2026
    Atualizado por: João Henrique Cavalheiro Grillo

    Descrição atualização: (Data, Atualizado por, Descrição, git)

    12/08/2026 João Henrique Cavalheiro Grillo: Foi incrementado a regra de bloqueios utilizada no itau espelhando a regra da procedure de projetos.

    18/08/2026 Leonardo Matheus Talarico: Foi modificado a forma como as devoluções são carregadas, desconsiderando totalmente informações da base 
    que possuem informações de retirada e foi introduzido nas linhas de insert da devolução o Set que verifica a quantidade de LinhasOrigens das 
    Devoluções para que possa entrar seus valores nas informações de Log

    24/08/2026 João Henrique Cavalheiro Grillo: Foi feito uma condicional para quando for atualizada as informações na tabela
    impedindo assim que após o horário em que a tabela do time de projetos é truncada, não seja feita nenhuma atualização
    após às 20h
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.Mailing',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @Agora datetime2(3) = log.FnDataHoraAtual(),
        @Hoje date,
        @Ontem date,
        @FimOntem datetime,
        @IdTipoOcorrenciaBloqueio int = 350,
        @IdProdutoColchao int = 9,
        @HoraLimiteExclusao tinyint = 8,
        @HoraCorte tinyint = 22,
        @LinhasOrigem int = 0,
        @LinhasInseridas int = 0,
        @LinhasAtualizadas int = 0,
        @MensagemErro varchar(max),
        @NumeroErro int,
        @LinhaErro int;

Set @Hoje = Convert(date, @Agora);
Set @Ontem = Dateadd(day, -1, @Hoje);

--/* Inicia o controle de logs */
Exec misitau.[log].ProcControles
    @TipoLog = 'Execucao',
    @NomeProcedure = @NomeProcedure,
    @StatusExecucao = 'Executando',
    @IdExecucao = @IdExecucao Output;

Begin Try

------------------------------> Horário de corte (depois do expurgo das 22h não carrega)

If Datepart(hour, @Agora) >= @HoraCorte
Begin

    Update etl.ControleCarga
    Set DataUltimaCarga = log.FnDataHoraAtual(),
        IdUltimaExecucao = @IdExecucao
    Where
        NomeTabela = @NomeTabela;

    Exec log.ProcControles
        @TipoLog = 'Atualizacao',
        @IdExecucao = @IdExecucao,
        @StatusExecucao = 'Concluida';

    Return;

End;

------------------------------> Validacao do controle de carga

Set @Etapa = 'Validacao do controle de carga';

If not exists (Select 1 From etl.ControleCarga Where NomeTabela = @NomeTabela)
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

--- | Mailing atual do time de projetos

Drop table if exists #DadosOrigem;
Create table #DadosOrigem (
    IdCarteira smallint,
    IdDevedor int not null
);

--- | Devedores a retirar (IdRetirada = 1)

Drop table if exists #Devolucoes;
Create table #Devolucoes (
    IdCarteira smallint,
    IdDevedor int not null
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Mailing de origem

Insert into #DadosOrigem With(Tablock) (
                                        IdCarteira,
                                        IdDevedor
                                    )
Select distinct
    a.IdCarteira,
    a.IdDevedor
From log.Mailing a
Where
    a.IdDevedor is not null;

Set @LinhasOrigem = @@Rowcount;

--- | Devoluções: devedor com parcela devolvida ontem, sem nenhuma parcela aberta e ainda ativo no mailing

Set @Etapa = 'Carga das devolucoes';

Insert into #Devolucoes With(Tablock) (
                                        IdCarteira,
                                        IdDevedor
                                      )
Select distinct
    b.IdCarteira,
    b.IdDevedor
From cob.Parcelas a
Inner join cob.Titulos b on b.IdTitulo = a.IdTitulo
Where
    a.DataDevolucao >= @Ontem
    and a.DataDevolucao < @Hoje
    and Not exists (Select 1
                    From cob.Parcelas c
                    Inner join cob.Titulos d on d.IdTitulo = c.IdTitulo
                    Where
                        d.IdCarteira = b.IdCarteira
                        and d.IdDevedor = b.IdDevedor
                        and c.IdSituacaoParcela = 'A')
    and (Exists (Select 1
                     From dbo.Mailing m
                     Where
                         m.IdCarteira = b.IdCarteira
                         and m.IdDevedor = b.IdDevedor
                         and m.IdRetirada is null)
             or (Not exists (Select 1
                             From dbo.Mailing m
                             Where
                                 m.IdCarteira = b.IdCarteira
                                 and m.IdDevedor = b.IdDevedor)
                 and Exists (Select 1
                             From #DadosOrigem o
                             Where
                                 o.IdCarteira = b.IdCarteira
                                 and o.IdDevedor = b.IdDevedor)));

--- | Bloqueio 'Colchão': ocorrência de ontem, produto @IdProdutoColchao, ainda ativo no mailing

Set @Etapa = 'Carga dos bloqueios (Colchão)';

Insert into #Devolucoes (
                            IdCarteira,
                            IdDevedor
                        )
Select distinct
    b.IdCarteira,
    a.IdDevedor
From oco.Ocorrencias a
Inner join cob.Titulos b on b.IdTitulo = a.IdTitulo
Where
    a.DataOcorrencia >= @Ontem
    and a.DataOcorrencia <= @FimOntem
    and a.IdTipoOcorrencia = @IdTipoOcorrenciaBloqueio
    and b.IdProduto = @IdProdutoColchao
    and (Exists (Select 1
                     From dbo.Mailing m
                     Where
                         m.IdCarteira = b.IdCarteira
                         and m.IdDevedor = a.IdDevedor
                         and m.IdRetirada is null)
             or (Not exists (Select 1
                             From dbo.Mailing m
                             Where
                                 m.IdCarteira = b.IdCarteira
                                 and m.IdDevedor = a.IdDevedor)
                 and Exists (Select 1
                             From #DadosOrigem o
                             Where
                                 o.IdCarteira = b.IdCarteira
                                 and o.IdDevedor = a.IdDevedor)));

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

Create clustered index CxDadosOrigem on #DadosOrigem (IdDevedor, IdCarteira);
Create clustered index CxDevolucoes on #Devolucoes (IdDevedor, IdCarteira);

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Insere devedores novos do mailing (comparação com nulo tratada: devedor sem carteira não duplica)

Insert into dbo.Mailing (
                        IdCarteira,
                        IdDevedor
                    )
Select
    a.IdCarteira,
    a.IdDevedor
From #DadosOrigem a
Where
    Not exists (Select 1
                From dbo.Mailing b
                Where
                    b.IdDevedor = a.IdDevedor
                    and (b.IdCarteira = a.IdCarteira
                         or (b.IdCarteira is null 
                             and a.IdCarteira is null)));

Set @LinhasInseridas = @@Rowcount;

--- | Retira devolvidos e bloqueados (IdRetirada = 1)

Update a
Set a.IdRetirada = 1
From dbo.Mailing a
Where
    Exists (Select 1
            From #Devolucoes b
            Where
                b.IdDevedor = a.IdDevedor
                and (b.IdCarteira is null
                     or Isnull(a.IdCarteira, b.IdCarteira) = b.IdCarteira));

Set @LinhasAtualizadas = @@Rowcount;

--- | Retira quem saiu do mailing de origem (IdRetirada = 2)

If Datepart(hour, @Agora) < @HoraLimiteExclusao
   and Exists (Select 1 From #DadosOrigem)
Begin

    Update a
    Set a.IdRetirada = 2
    From dbo.Mailing a
    Where
        a.IdRetirada is null
        and Not exists (Select 1
                        From #DadosOrigem b
                        Where
                            b.IdDevedor = a.IdDevedor
                            and Isnull(a.IdCarteira, b.IdCarteira) = b.IdCarteira);

    Set @LinhasAtualizadas += @@Rowcount;

End;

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
    @NomeTabelaOrigem = 'log.Mailing',
    @NomeTabelaDestino = @NomeTabela,
    @LinhasOrigem = @LinhasOrigem,
    @LinhasInseridas = @LinhasInseridas,
    @LinhasAtualizadas = @LinhasAtualizadas;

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