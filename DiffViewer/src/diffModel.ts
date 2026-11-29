import { processFile, type FileDiffMetadata } from '@pierre/diffs';

export interface FileContents {
  oldContents: string | null;
  newContents: string | null;
}

export function parseDiff(patch: string, path: string, contents?: FileContents): FileDiffMetadata {
  const diff = processFile(patch, {
    disableLineMatching: patch.length > 500000,
    throwOnError: true,
    ...(contents && {
      oldFile: { name: path, contents: contents.oldContents ?? '' },
      newFile: { name: path, contents: contents.newContents ?? '' },
    }),
  });
  if (!diff) throw new Error('The patch could not be displayed.');
  diff.name = path;
  return diff;
}
