GO
ALTER TABLE [itau].[DevedoresDia360] ADD  CONSTRAINT [DfDevedoresDia360DataHoraCarga]  DEFAULT (getdate()) FOR [DataHoraCarga]
GO