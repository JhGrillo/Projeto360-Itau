/****** Object:  StoredProcedure [dbo].[ProcAcordos]    Script Date: 14/12/2026 11:52:46 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [dbo].[ProcAcordos] 
  @DataReprocessamento datetime2(3) = null  /* opcional: força releitura a partir desta data */
as

------------------------------> Descrição da procedure

/*
  Padrão de escrita: PascalCase
  Nome: ProcAcordos
  DataCriação: 24/07/2026
  Criado por: Leonardo Matheus Talarico
  DataAtualização: 29/07/2026
  Atualizado por: João Henrique Cavalheiro Grillo
  Descrição atualização: (Data, Atualizado por, Descrição, git)

  27/07/2026 João Henrique Cavalheiro Grillo: Foi incluido a captura dos vencimentos a partir da ultima data de atualização, para atender o processo de vencimentos360.
  29/07/2026 João Henrique Cavalheiro Grillo: Incluido na comparação do Not exists a data de cancelamento e proposta para atualizar casos que tiveram alterações no dia
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.Acordos',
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
        @LinhaErro int,
        @CortePagamento date,
        @DataDia date,
        @Amanha date,
        @IdMaximoOrigem bigint,
        @CargaDoDia bit;

/* Inicia o controle de logs */
Exec misitau.[log].ProcControles
    @TipoLog = 'Execucao',
    @NomeProcedure = @NomeProcedure,
    @StatusExecucao = 'Executando',
    @IdExecucao = @IdExecucao OUTPUT;

Begin Try

------------------------------> Leitura do controle de carga

Set @Etapa = 'Leitura do controle de carga';

Select
    @UltimoId = Isnull(UltimoId, 0),
    @UltimaData = Coalesce(@DataReprocessamento, Dateadd(minute, -MargemMinutos, UltimaDataAtualizacao), DataInicioCarga),
    @DataInicioCarga = DataInicioCarga,
    @DiasReprocessamento = DiasReprocessamento,
    @CargaDoDia = CargaDoDia
From etl.ControleCarga
Where
    NomeTabela = @NomeTabela;

If @@Rowcount = 0
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

/* Cópia do dia (CargaDoDia = 1): "do dia" = acordos incluídos, cancelados, com proposta aprovada,
   com parcela vencendo ou com parcela paga no dia. As janelas de data passam a ser o dia, e não o watermark. */
If @CargaDoDia = 1
Begin

    Set @DataDia = Convert(date, Coalesce(@DataReprocessamento, @Agora));
    Set @Amanha = Dateadd(day, 1, Convert(date, @Agora));
    Set @DataInicioCarga = @DataDia;
    Set @UltimaData = Convert(datetime2(3), @DataDia);
    Set @DiasReprocessamento = 0;

End;

/* Destino vazio (primeira carga, truncate manual ou expurgo) => recomeça do zero */
If Not exists (Select 1 From dbo.Acordos)
Begin
    Set @UltimoId = 0;
    Set @UltimaData = Coalesce(@DataReprocessamento, @DataInicioCarga);
End;

--------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

--- | Acordos

If Object_id('Tempdb..#Acordos') Is not null Drop table #Acordos;
Create table #Acordos (
  IdAcordo int,
  IdTipoAcordo tinyint,
  IdDevedor int,
  Plano tinyint,
  IdNegociadorResponsavel int,
  DataInclusao datetime,
  IdUsuarioInclusao int,
  Proposta char(1),
  DataAprovacaoProposta datetime,
  IdStatusAcordo tinyint,
  CodigoAcordoCliente varchar(64),
  DataCancelamento datetime,
  IdUsuarioCancelamento int
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

If @CargaDoDia = 1 and @UltimoId = 0
Begin

    /* Guarda o maior IdAcordo da origem ANTES de ler. O controle passa a valer a partir dele: o "Id > UltimoId" traz
       só acordos realmente novos, e os acordos antigos do dia entram pelas datas (sem puxar o histórico). */
    Set @IdMaximoOrigem = (Select Max(IdAcordo) From cob.Acordos);

  --- | Acordos do dia: incluídos, cancelados, aprovados, com parcela vencendo ou paga
  Insert into #Acordos (
            IdAcordo,
            IdTipoAcordo,
            IdDevedor,
            Plano,
            IdNegociadorResponsavel,
            DataInclusao,
            IdUsuarioInclusao,
            Proposta,
            DataAprovacaoProposta,
            IdStatusAcordo,
            CodigoAcordoCliente,
            DataCancelamento,
            IdUsuarioCancelamento
            )
  Select
    IdAcordo,
    IdTipoAcordo,
    IdDevedor,
    Plano,
    IdNegociadorResponsavel,
    DataInclusao,
    IdUsuarioInclusao,
    Proposta,
    DataAprovacaoProposta,
    IdStatusAcordo,
    CodigoAcordoCliente,
    DataCancelamento,
    IdUsuarioCancelamento
  From misitau.cob.Acordos a
  Where
    DataInclusao >= @DataDia
    or DataCancelamento >= @DataDia
    or DataAprovacaoProposta >= @DataDia
    
  union

  Select
    a.IdAcordo,
    a.IdTipoAcordo,
    a.IdDevedor,
    a.Plano,
    a.IdNegociadorResponsavel,
    a.DataInclusao,
    a.IdUsuarioInclusao,
    a.Proposta,
    a.DataAprovacaoProposta,
    a.IdStatusAcordo,
    a.CodigoAcordoCliente,
    a.DataCancelamento,
    a.IdUsuarioCancelamento
  From misitau.cob.Acordos a
  Where
    Exists (Select 1
        From misitau.cob.AcordosParcelasPagar b
        Where
                    b.IdAcordo = a.IdAcordo
                    and ((b.DataVencimento >= @DataDia 
                          and b.DataVencimento < @Amanha)
                          or b.DataPagamento >= @DataDia));

  Set @LinhasOrigem += @@RowCount;

End
Else
Begin

  Insert into #Acordos (
            IdAcordo,
            IdTipoAcordo,
            IdDevedor,
            Plano,
            IdNegociadorResponsavel,
            DataInclusao,
            IdUsuarioInclusao,
            Proposta,
            DataAprovacaoProposta,
            IdStatusAcordo,
            CodigoAcordoCliente,
            DataCancelamento,
            IdUsuarioCancelamento
            )
  Select
    IdAcordo,
    IdTipoAcordo,
    IdDevedor,
    Plano,
    IdNegociadorResponsavel,
    DataInclusao,
    IdUsuarioInclusao,
    Proposta,
    DataAprovacaoProposta,
    IdStatusAcordo,
    CodigoAcordoCliente,
    DataCancelamento,
    IdUsuarioCancelamento
  From misitau.cob.Acordos a
  Where
    a.IdAcordo > @UltimoId;

  Set @LinhasOrigem += @@RowCount;

  If @UltimaData is not null
  Begin

    Set @CortePagamento = Dateadd(day, -@DiasReprocessamento, Convert(date, @UltimaData));

    --- | Acordos já existentes (Id <= UltimoId) com mudança desde a última carga: aprovados, cancelados ou com pagamento recente.
        --- | UNION: o mesmo acordo pode cair nas duas condições e o staging tem chave única.
    Insert into #Acordos With(Tablock) (
                      IdAcordo,
                      IdTipoAcordo,
                      IdDevedor,
                      Plano,
                      IdNegociadorResponsavel,
                      DataInclusao,
                      IdUsuarioInclusao,
                      Proposta,
                      DataAprovacaoProposta,
                      IdStatusAcordo,
                      CodigoAcordoCliente,
                      DataCancelamento,
                      IdUsuarioCancelamento
                       )
    Select
      a.IdAcordo,
      a.IdTipoAcordo,
      a.IdDevedor,
      a.Plano,
      a.IdNegociadorResponsavel,
      a.DataInclusao,
      a.IdUsuarioInclusao,
      a.Proposta,
      a.DataAprovacaoProposta,
      a.IdStatusAcordo,
      a.CodigoAcordoCliente,
      a.DataCancelamento,
      a.IdUsuarioCancelamento
    From misitau.cob.Acordos a
    Where
      a.IdAcordo <= @UltimoId
      and (a.DataCancelamento >= @UltimaData
        or a.DataAprovacaoProposta >= @UltimaData)

    union

    Select
      a.IdAcordo,
      a.IdTipoAcordo,
      a.IdDevedor,
      a.Plano,
      a.IdNegociadorResponsavel,
      a.DataInclusao,
      a.IdUsuarioInclusao,
      a.Proposta,
      a.DataAprovacaoProposta,
      a.IdStatusAcordo,
      a.CodigoAcordoCliente,
      a.DataCancelamento,
      a.IdUsuarioCancelamento
    From misitau.cob.Acordos a
    Where
      a.IdAcordo <= @UltimoId
      and Exists (Select 1
                        From cob.AcordosParcelasPagar p
                        Where
                            p.IdAcordo = a.IdAcordo
                            and p.DataPagamento >= @CortePagamento);

    Set @LinhasOrigem += @@Rowcount;

  End;

End;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Cria index não clusterizado */
Create nonclustered index IxAcordos on #Acordos (IdAcordo);

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Select 
    @NovoUltimoId = Coalesce(@IdMaximoOrigem, Max(IdAcordo)) 
From #Acordos;

If @IdOrfaoMin is not null and @IdOrfaoMin - 1 < Isnull(@NovoUltimoId, @IdOrfaoMin)
    Set @NovoUltimoId = @IdOrfaoMin - 1;

Select 
    @NovaUltimaData = Max(v.Data)
From #Acordos s
Cross apply (Values (s.DataInclusao), (s.DataAprovacaoProposta), (s.DataCancelamento)) v(Data)
Where
    v.Data <= Dateadd(day, 1, @Agora); /* ignora datas futuras inválidas */

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update a
set a.IdTipoAcordo = b.IdTipoAcordo,
  a.IdDevedor = b.IdDevedor,
  a.Plano = b.Plano,
  a.IdNegociadorResponsavel = b.IdNegociadorResponsavel,
  a.DataInclusao = b.DataInclusao,
  a.IdUsuarioInclusao = b.IdUsuarioInclusao,
  a.Proposta = b.Proposta,
  a.DataAprovacaoProposta = b.DataAprovacaoProposta,
  a.IdStatusAcordo = b.IdStatusAcordo,
  a.CodigoAcordoCliente = b.CodigoAcordoCliente,
  a.DataCancelamento = b.DataCancelamento,
  a.IdUsuarioCancelamento = b.IdUsuarioCancelamento
From misitau.dbo.Acordos a
inner join #Acordos b on a.IdAcordo = b.IdAcordo
Where 
  Exists (Select a.IdTipoAcordo, a.IdDevedor, a.Plano, a.IdNegociadorResponsavel, a.DataInclusao, a.IdUsuarioInclusao, a.Proposta, a.DataAprovacaoProposta,
           a.IdStatusAcordo, a.CodigoAcordoCliente, a.DataCancelamento, a.IdUsuarioCancelamento
      Except
      Select b.IdTipoAcordo, b.IdDevedor, b.Plano, b.IdNegociadorResponsavel, b.DataInclusao, b.IdUsuarioInclusao, b.Proposta, b.DataAprovacaoProposta,
           b.IdStatusAcordo, b.CodigoAcordoCliente, b.DataCancelamento, b.IdUsuarioCancelamento);

set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into misitau.dbo.Acordos (
            IdAcordo,
            IdTipoAcordo,
            IdDevedor,
            Plano,
            IdNegociadorResponsavel,
            DataInclusao,
            IdUsuarioInclusao,
            Proposta,
            DataAprovacaoProposta,
            IdStatusAcordo,
            CodigoAcordoCliente,
            DataCancelamento,
            IdUsuarioCancelamento
            )
Select distinct
  a.IdAcordo,
  a.IdTipoAcordo,
  a.IdDevedor,
  a.Plano,
  a.IdNegociadorResponsavel,
  a.DataInclusao,
  a.IdUsuarioInclusao,
  a.Proposta,
  a.DataAprovacaoProposta,
  a.IdStatusAcordo,
  a.CodigoAcordoCliente,
  a.DataCancelamento,
  a.IdUsuarioCancelamento
From #Acordos a With(nolock)
Where
  Not exists (Select 1
        From misitau.dbo.Acordos b With(nolock)
        Where
          a.IdAcordo = b.IdAcordo);

Set @LinhasInseridas = @@RowCount;

------------------------------> Atualizacao de dados

Set @Etapa = 'Atualizacao de dados';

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
    @NomeTabelaOrigem = 'cob.Acordos',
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
