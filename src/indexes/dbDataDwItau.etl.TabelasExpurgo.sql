GO
ALTER TABLE [etl].[TabelasExpurgo] ADD  CONSTRAINT [DfTabelasExpurgoMesesRetencao]  DEFAULT ((3)) FOR [MesesRetencao]
GO
ALTER TABLE [etl].[TabelasExpurgo] ADD  CONSTRAINT [DfTabelasExpurgoHoraExpurgo]  DEFAULT ('00:30') FOR [HoraExpurgo]
GO
ALTER TABLE [etl].[TabelasExpurgo] ADD  CONSTRAINT [DfTabelasExpurgoAtivo]  DEFAULT ((1)) FOR [Ativo]
GO
ALTER TABLE [etl].[TabelasExpurgo]  WITH CHECK ADD  CONSTRAINT [CkTabelasExpurgoMesesRetencao] CHECK  (([MesesRetencao]>=(1)))
GO
ALTER TABLE [etl].[TabelasExpurgo] CHECK CONSTRAINT [CkTabelasExpurgoMesesRetencao]
GO
