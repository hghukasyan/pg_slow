import { site } from '../data/site';

export type GitHubRepoMeta = {
  stars: number | null;
  forks: number | null;
  openIssues: number | null;
  description: string | null;
  latestRelease: {
    tag: string;
    name: string;
    url: string;
    publishedAt: string | null;
  } | null;
  contributors: Array<{ login: string; avatarUrl: string; htmlUrl: string }>;
  fetchedAt: string;
  source: 'api' | 'fallback';
};

const FALLBACK: GitHubRepoMeta = {
  stars: null,
  forks: null,
  openIssues: null,
  description: site.description,
  latestRelease: {
    tag: `v${site.version}`,
    name: site.version,
    url: `${site.repo.url}/releases/tag/v${site.version}`,
    publishedAt: '2026-12-10',
  },
  contributors: [
    {
      login: site.maintainer.github,
      avatarUrl: `https://github.com/${site.maintainer.github}.png?size=96`,
      htmlUrl: site.maintainer.githubUrl,
    },
  ],
  fetchedAt: new Date(0).toISOString(),
  source: 'fallback',
};

async function fetchJson<T>(url: string): Promise<T | null> {
  try {
    const res = await fetch(url, {
      headers: {
        Accept: 'application/vnd.github+json',
        'User-Agent': 'pg_slow-website-build',
        'X-GitHub-Api-Version': '2022-11-28',
      },
    });
    if (!res.ok) return null;
    return (await res.json()) as T;
  } catch {
    return null;
  }
}

/**
 * Build-time GitHub metadata. No tokens. Graceful fallback if API is unavailable.
 */
export async function getGitHubMeta(): Promise<GitHubRepoMeta> {
  const { owner, name } = site.repo;
  const base = `https://api.github.com/repos/${owner}/${name}`;

  const [repo, release, contributors] = await Promise.all([
    fetchJson<{
      stargazers_count: number;
      forks_count: number;
      open_issues_count: number;
      description: string | null;
    }>(base),
    fetchJson<{
      tag_name: string;
      name: string | null;
      html_url: string;
      published_at: string | null;
    }>(`${base}/releases/latest`),
    fetchJson<Array<{ login: string; avatar_url: string; html_url: string }>>(
      `${base}/contributors?per_page=12`,
    ),
  ]);

  if (!repo && !release) {
    return { ...FALLBACK, fetchedAt: new Date().toISOString() };
  }

  return {
    stars: repo?.stargazers_count ?? null,
    forks: repo?.forks_count ?? null,
    openIssues: repo?.open_issues_count ?? null,
    description: repo?.description ?? site.description,
    latestRelease: release
      ? {
          tag: release.tag_name,
          name: release.name ?? release.tag_name,
          url: release.html_url,
          publishedAt: release.published_at,
        }
      : FALLBACK.latestRelease,
    contributors: (contributors ?? FALLBACK.contributors).map((c) => ({
      login: c.login,
      avatarUrl: 'avatar_url' in c ? c.avatar_url : c.avatarUrl,
      htmlUrl: 'html_url' in c ? c.html_url : c.htmlUrl,
    })),
    fetchedAt: new Date().toISOString(),
    source: 'api',
  };
}

export function formatCount(n: number | null | undefined): string {
  if (n == null) return '—';
  if (n >= 1000) return `${(n / 1000).toFixed(1).replace(/\.0$/, '')}k`;
  return String(n);
}
