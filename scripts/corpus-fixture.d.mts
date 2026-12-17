export function corpusFixture(input: string | URL): { path: string; reason?: string }
export function requireCorpusFixture(input: string | URL, skip: (reason: string) => void): string
export function readCorpusFixture(input: string | URL, skip: (reason: string) => void): Buffer
