import {
  CodeView, setLanguageOverride, i18n, type CodeViewOptions,
} from '@pierre/diffs';
import { parseDiff, type FileContents } from './diffModel';

interface Request {
  id: string; path: string; patch: string; split: boolean; wrap: boolean; expand: boolean; locale: string;
}
interface Bridge {
  postMessage(message: object): Promise<FileContents>;
}
declare global {
  interface Window {
    webkit: { messageHandlers: { diffViewer: Bridge } };
    diffViewer: { render: (request: Request) => Promise<void> };
  }
}

const bridge = window.webkit.messageHandlers.diffViewer;
const root = document.querySelector<HTMLElement>('#viewport')!;
let viewer: CodeView | undefined;
let renderID: string | undefined;
const languages: Record<string, string> = {
  swift: 'swift', ts: 'typescript', tsx: 'tsx', js: 'javascript', jsx: 'jsx',
  json: 'json', yaml: 'yaml', yml: 'yaml', md: 'markdown', css: 'css', html: 'html',
  sh: 'shellscript', bash: 'shellscript', py: 'python', rs: 'rust', go: 'go',
  sql: 'sql', toml: 'toml', xml: 'xml', m: 'objective-c', h: 'c', c: 'c', cpp: 'cpp',
};

window.diffViewer = {
  async render(request) {
    renderID = request.id;
    const largePatch = request.patch.length > 500000;
    let metadata = parseDiff(request.patch, request.path);
    if (metadata.type === 'change' || metadata.type === 'rename-changed') {
      try {
        const contents = await bridge.postMessage({ kind: 'contents', id: request.id });
        if (renderID !== request.id) return;
        metadata = parseDiff(request.patch, request.path, contents);
      } catch (error) {
        if (renderID !== request.id) return;
        // A bounded full-file read may fail while the patch remains available.
        if (request.expand) throw error;
        await bridge.postMessage({
          kind: 'contextUnavailable', id: request.id,
          message: error instanceof Error ? error.message : String(error),
        });
      }
    }
    if (renderID !== request.id) return;
    viewer?.cleanUp(); root.replaceChildren(); root.scrollTop = 0;
    setLanguageOverride(metadata, languages[request.path.split('.').pop() ?? ''] ?? 'text');
    const chinese = request.locale.startsWith('zh');
    i18n.set({ locale: request.locale, messages: chinese ? {
      expandAll: '展开全部', expandLine: '显示完整行',
      unmodifiedLines: '{count} 行未改动',
      noNewlineAtEndOfFile: '文件末尾没有换行',
    } : {} });
    const options: CodeViewOptions<undefined, undefined> = {
      diffStyle: request.split ? 'split' : 'unified',
      overflow: request.wrap ? 'wrap' : 'scroll',
      theme: { light: 'pierre-light', dark: 'pierre-dark' }, themeType: 'system',
      preferredHighlighter: 'shiki-js', disableFileHeader: true,
      hunkSeparators: 'line-info-basic', expansionLineCount: 20,
      expandUnchanged: request.expand, lineDiffType: largePatch ? 'none' : 'word',
      parseDiffOptions: { disableLineMatching: largePatch },
      tokenizeMaxLineLength: 2000, tokenizeMaxLength: 500000,
      unsafeCSS: ':host { --diffs-font-family: ui-monospace, SFMono-Regular, Menlo, monospace; --diffs-font-size: 12px; --diffs-line-height: 22px; }',
    };
    viewer = new CodeView({ ...options, itemMetrics: { lineHeight: 22, diffHeaderHeight: 0 },
      layout: { paddingTop: 0, paddingBottom: 8, gap: 0 } });
    viewer.setup(root);
    viewer.setItems([{ id: request.id, type: 'diff', fileDiff: metadata }]);
    viewer.scrollTo({ type: 'position', position: 0, behavior: 'instant' });
  },
};
window.addEventListener('error', event => {
  void bridge.postMessage({ kind: 'error', message: event.message });
});
window.addEventListener('unhandledrejection', event => {
  void bridge.postMessage({ kind: 'error', message: String(event.reason) });
});
void bridge.postMessage({ kind: 'ready' });
