export const site = {
  name: 'pg_slow',
  tagline: 'SQL-native PostgreSQL performance investigation',
  description:
    'A PostgreSQL extension for investigating slow queries, workload regressions, lock contention, structural issues, and configuration signals directly from SQL—without an external agent, background worker, or separate monitoring service.',
  url: 'https://hghukasyan.github.io',
  website: 'https://hghukasyan.github.io/pg_slow/',
  repo: {
    owner: 'hghukasyan',
    name: 'pg_slow',
    url: 'https://github.com/hghukasyan/pg_slow',
    issues: 'https://github.com/hghukasyan/pg_slow/issues',
    discussions: 'https://github.com/hghukasyan/pg_slow/discussions',
    releases: 'https://github.com/hghukasyan/pg_slow/releases',
    license: 'https://github.com/hghukasyan/pg_slow/blob/main/LICENSE',
    contributing: 'https://github.com/hghukasyan/pg_slow/blob/main/CONTRIBUTING.md',
    security: 'https://github.com/hghukasyan/pg_slow/blob/main/SECURITY.md',
  },
  version: '1.0.3',
  releaseStatus: 'stable' as const,
  license: 'Apache-2.0',
  licenseName: 'Apache License 2.0',
  postgresVersions: '14–18',
  postgresVersionsList: ['14', '15', '16', '17', '18'] as const,
  requires: ['pg_stat_statements'] as const,
  maintainer: {
    name: 'Hayk Ghukasyan',
    github: 'hghukasyan',
    githubUrl: 'https://github.com/hghukasyan',
    role: 'Founder & maintainer',
  },
  install: {
    source: ['make', 'sudo make install'],
    create: [
      'CREATE EXTENSION pg_stat_statements;',
      'CREATE EXTENSION pg_slow;',
    ],
    investigate: 'SELECT * FROM pg_slow_investigate();',
  },
  keywords: [
    'PostgreSQL',
    'performance',
    'slow queries',
    'pg_stat_statements',
    'diagnostics',
    'investigation',
    'lock contention',
    'open source',
    'SQL extension',
  ],
} as const;

export type SiteConfig = typeof site;
