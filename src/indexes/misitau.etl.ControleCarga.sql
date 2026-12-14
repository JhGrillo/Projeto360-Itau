GO
ALTER TABLE [ETL].[ControleCarga] ADD  CONSTRAINT [DfControleCargaAtivo]  DEFAULT ((1)) FOR [Ativo]
GO
ALTER TABLE [ETL].[ControleCarga] ADD  CONSTRAINT [DfControleCargaMargemMinutos]  DEFAULT ((60)) FOR [MargemMinutos]
GO
ALTER TABLE [ETL].[ControleCarga] ADD  CONSTRAINT [DfControleCargaDiasReprocessamento]  DEFAULT ((0)) FOR [DiasReprocessamento]
GO
ALTER TABLE [ETL].[ControleCarga] ADD  CONSTRAINT [DfControleCargaFrequenciaMinutos]  DEFAULT ((60)) FOR [FrequenciaMinutos]
GO
ALTER TABLE [ETL].[ControleCarga] ADD  CONSTRAINT [DfControleCargaCargaDoDia]  DEFAULT ((0)) FOR [CargaDoDia]
GO
ALTER TABLE [ETL].[TabelasExpurgo] ADD  CONSTRAINT [DfTabelasExpurgoAtivo]  DEFAULT ((1)) FOR [Ativo]
GO
ALTER TABLE [ETL].[ControleCarga]  WITH CHECK ADD  CONSTRAINT [CkControleCargaDiasReprocessamento] CHECK  (([DiasReprocessamento]>=(0)))
GO
ALTER TABLE [ETL].[ControleCarga] CHECK CONSTRAINT [CkControleCargaDiasReprocessamento]
GO
ALTER TABLE [ETL].[ControleCarga]  WITH CHECK ADD  CONSTRAINT [CkControleCargaFrequenciaMinutos] CHECK  (([FrequenciaMinutos]>(0)))
GO
ALTER TABLE [ETL].[ControleCarga] CHECK CONSTRAINT [CkControleCargaFrequenciaMinutos]
GO
ALTER TABLE [ETL].[ControleCarga]  WITH CHECK ADD  CONSTRAINT [CkControleCargaMargemMinutos] CHECK  (([MargemMinutos]>=(0)))
GO
ALTER TABLE [ETL].[ControleCarga] CHECK CONSTRAINT [CkControleCargaMargemMinutos]
GO
ALTER TABLE [ETL].[ControleCarga]  WITH CHECK ADD  CONSTRAINT [CkControleCargaTipoCarga] CHECK  (([TipoCarga]='Regra' OR [TipoCarga]='Snapshot' OR [TipoCarga]='Janela' OR [TipoCarga]='Append' OR [TipoCarga]='Incremental' OR [TipoCarga]='Completa'))
GO
ALTER TABLE [ETL].[ControleCarga] CHECK CONSTRAINT [CkControleCargaTipoCarga]
GO