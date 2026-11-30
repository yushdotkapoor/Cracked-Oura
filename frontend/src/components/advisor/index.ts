/**
 * The Advisor page's building blocks (page: src/pages/AdvisorPage.tsx, conversation store:
 * src/hooks/useChat.ts, API client: src/lib/advisor-api.ts).
 */
import './advisor.css';

export { AdvisorUiContext, useAdvisorUi, type AdvisorUi } from './context';
export { AssistantMessage, UserMessage } from './ChatMessages';
export { Composer, type ComposerHandle } from './Composer';
export { EmptyChat, SuggestionButton } from './EmptyChat';
export { ErrorCard, INSTALL_COMMAND } from './ErrorCard';
export { Markdown } from './Markdown';
export { balanceStreamingMarkdown, splitNumbers } from './markdown-plugins';
export { ModelChip, ModelSheet } from './ModelPicker';
export { ToolSteps } from './ToolSteps';
export { ToolVisual } from './ToolVisual';
export { pickFeatured, announcementFor } from './featured';
export { buildSuggestions, type Suggestion } from './suggestions';
export { describeStep, rangeLabel, formatMetricValue } from './describe';
export { useAdvisorData, type AdvisorDataContext } from './useAdvisorData';
export { useAdvisorModels, type AdvisorModelsState } from './useAdvisorModels';
export { useKeyboardInset, useStickToBottom } from './scrolling';
