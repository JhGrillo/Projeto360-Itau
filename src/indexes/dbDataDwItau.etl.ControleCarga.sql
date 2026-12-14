GO
ALTER TABLE [etl].[ControleCarga] ADD  CONSTRAINT [DfControleCargaAtivo]  DEFAULT ((1)) FOR [Ativo]
GO
ALTER TABLE [etl].[ControleCarga] ADD  CONSTRAINT [DfControleCargaMargemMinutos]  DEFAULT ((60)) FOR [MargemMinutos]
GO
ALTER TABLE [etl].[ControleCarga] ADD  CONSTRAINT [DfControleCargaDiasReprocessamento]  DEFAULT ((0)) FOR [DiasReprocessamento]
GO
ALTER TABLE [etl].[ControleCarga] ADD  CONSTRAINT [DfControleCargaFrequenciaMinutos]  DEFAULT ((60)) FOR [FrequenciaMinutos]
GO
ALTER TABLE [etl].[ControleCarga] ADD  CONSTRAINT [DfControleCargaCargaDoDia]  DEFAULT ((0)) FOR [CargaDoDia]
GO
ALTER TABLE [etl].[ControleCarga]  WITH CHECK ADD  CONSTRAINT [CkControleCargaDiasReprocessamento] CHECK  (([DiasReprocessamento]>=(0)))
GO
ALTER TABLE [etl].[ControleCarga] CHECK CONSTRAINT [CkControleCargaDiasReprocessamento]
GO
ALTER TABLE [etl].[ControleCarga]  WITH CHECK ADD  CONSTRAINT [CkControleCargaFrequenciaMinutos] CHECK  (([FrequenciaMinutos]>(0)))
GO
ALTER TABLE [etl].[ControleCarga] CHECK CONSTRAINT [CkControleCargaFrequenciaMinutos]
GO
ALTER TABLE [etl].[ControleCarga]  WITH CHECK ADD  CONSTRAINT [CkControleCargaMargemMinutos] CHECK  (([MargemMinutos]>=(0)))
GO
ALTER TABLE [etl].[ControleCarga] CHECK CONSTRAINT [CkControleCargaMargemMinutos]
GO
ALTER TABLE [etl].[ControleCarga]  WITH CHECK ADD  CONSTRAINT [CkControleCargaTipoCarga] CHECK  (([TipoCarga]='Completa' OR [TipoCarga]='Incremental' OR [TipoCarga]='Append' OR [TipoCarga]='Janela' OR [TipoCarga]='Snapshot' OR [TipoCarga]='Regra'))
GO
ALTER TABLE [etl].[ControleCarga] CHECK CONSTRAINT [CkControleCargaTipoCarga]
GO