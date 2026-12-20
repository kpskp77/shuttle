// VitePress configuration for the shuttle documentation site.
//
// The site renders this directory only. Every English page has a Chinese twin at the mirrored path
// under zh/, so each sidebar spells the same list once per language. A dead cross-reference fails
// the build, which is what makes `just docs-build` the link check for the whole site.
import { defineConfig } from 'vitepress'

const repo = 'https://github.com/kpskp77/shuttle'

// GitHub's heading anchor algorithm, so an anchor written for the repository README resolves on the
// site as well (VitePress's default turns CJK punctuation into a separator instead).
const githubSlug = (heading: string) =>
  heading
    .trim()
    .toLowerCase()
    .replace(/[^\p{L}\p{N}\p{M}\s_-]/gu, '')
    .replace(/\s+/g, '-')

// API sidebar groups, in the order the reference reads.
const apiEn = [
  {
    text: 'Shared',
    items: [{ text: 'Codec and binary layout', link: '/api/codec' }],
  },
  {
    text: 'C++',
    link: '/api/cpp',
    items: [
      { text: 'Codec', link: '/api/cpp/codec' },
      { text: 'Publishing and subscribing', link: '/api/cpp/publish' },
      { text: 'Triggers and Gate', link: '/api/cpp/triggers' },
      { text: 'Mailbox', link: '/api/cpp/mailbox' },
      { text: 'Request and response', link: '/api/cpp/requester' },
    ],
  },
  {
    text: 'SystemVerilog',
    link: '/api/sv',
    items: [
      { text: 'Codec', link: '/api/sv/codec' },
      { text: 'Publishing and subscribing', link: '/api/sv/publish' },
      { text: 'Triggers', link: '/api/sv/triggers' },
      { text: 'Mailbox', link: '/api/sv/mailbox' },
      { text: 'Request and response', link: '/api/sv/requester' },
    ],
  },
]

const apiZh = [
  {
    text: '共享',
    items: [{ text: '编解码与二进制布局', link: '/zh/api/codec' }],
  },
  {
    text: 'C++',
    link: '/zh/api/cpp',
    items: [
      { text: '编解码', link: '/zh/api/cpp/codec' },
      { text: '发布与订阅', link: '/zh/api/cpp/publish' },
      { text: '延迟触发与 Gate', link: '/zh/api/cpp/triggers' },
      { text: 'Mailbox', link: '/zh/api/cpp/mailbox' },
      { text: '请求与应答', link: '/zh/api/cpp/requester' },
    ],
  },
  {
    text: 'SystemVerilog',
    link: '/zh/api/sv',
    items: [
      { text: '编解码', link: '/zh/api/sv/codec' },
      { text: '发布与订阅', link: '/zh/api/sv/publish' },
      { text: '延迟触发', link: '/zh/api/sv/triggers' },
      { text: 'Mailbox', link: '/zh/api/sv/mailbox' },
      { text: '请求与应答', link: '/zh/api/sv/requester' },
    ],
  },
]

const enSidebar = [
  {
    text: 'Getting started',
    items: [{ text: 'Install and build', link: '/getting-started' }],
  },
  {
    text: 'User guide',
    items: [
      { text: 'Concepts', link: '/concepts' },
      { text: 'Recipes', link: '/recipes' },
    ],
  },
  {
    text: 'API reference',
    items: [{ text: 'Overview', link: '/api/' }, ...apiEn],
  },
  {
    text: 'Design',
    items: [
      { text: 'Architecture', link: '/architecture' },
      { text: 'Backends', link: '/backends' },
      { text: 'Positioning', link: '/positioning' },
    ],
  },
  {
    text: 'Contributing',
    items: [{ text: 'Adding a backend', link: '/contributing/backends' }],
  },
]

const zhSidebar = [
  {
    text: '开始使用',
    items: [{ text: '安装与构建', link: '/zh/getting-started' }],
  },
  {
    text: '用户指南',
    items: [
      { text: '概念', link: '/zh/concepts' },
      { text: '常见任务', link: '/zh/recipes' },
    ],
  },
  {
    text: 'API 参考',
    items: [
      { text: '概览', link: '/zh/api/' },
      ...apiZh,
    ],
  },
  {
    text: '设计',
    items: [
      { text: '架构', link: '/zh/architecture' },
      { text: '后端', link: '/zh/backends' },
      { text: '定位', link: '/zh/positioning' },
    ],
  },
  {
    text: '贡献',
    items: [{ text: '新增后端', link: '/zh/contributing/backends' }],
  },
]

export default defineConfig({
  title: 'shuttle',
  description: 'Typed publish-subscribe delivery for EDA simulation, in C++ and SystemVerilog',
  // A project Pages site is served from /shuttle/; local dev and preview serve from /.
  base: process.env.VP_BASE ?? '/',
  cleanUrls: true,
  lastUpdated: true,
  markdown: {
    languageAlias: { systemverilog: 'verilog' },
    anchor: { slugify: githubSlug },
  },

  locales: {
    root: {
      label: 'English',
      lang: 'en-US',
      themeConfig: {
        nav: [
          { text: 'Docs', link: '/getting-started', activeMatch: '/getting-started|/concepts|/recipes|/api/' },
          { text: 'Architecture', link: '/architecture' },
          { text: 'Backends', link: '/backends' },
        ],
        sidebar: enSidebar,
        outline: { label: 'On this page', level: [2, 3] },
        editLink: { pattern: `${repo}/edit/main/docs/:path`, text: 'Edit this page on GitHub' },
        docFooter: { prev: 'Previous', next: 'Next' },
        lastUpdated: { text: 'Last updated' },
        returnToTopLabel: 'Back to top',
        sidebarMenuLabel: 'Menu',
        darkModeSwitchLabel: 'Theme',
        langMenuLabel: 'Change language',
      },
    },
    zh: {
      label: '简体中文',
      lang: 'zh-CN',
      link: '/zh/',
      themeConfig: {
        nav: [
          { text: '文档', link: '/zh/getting-started', activeMatch: '/zh/getting-started|/zh/concepts|/zh/recipes|/zh/api/' },
          { text: '架构', link: '/zh/architecture' },
          { text: '后端', link: '/zh/backends' },
        ],
        sidebar: zhSidebar,
        outline: { label: '本页内容', level: [2, 3] },
        editLink: { pattern: `${repo}/edit/main/docs/:path`, text: '在 GitHub 上编辑此页' },
        docFooter: { prev: '上一页', next: '下一页' },
        lastUpdated: { text: '最后更新' },
        returnToTopLabel: '回到顶部',
        sidebarMenuLabel: '目录',
        darkModeSwitchLabel: '主题',
        langMenuLabel: '切换语言',
      },
    },
  },

  themeConfig: {
    socialLinks: [{ icon: 'github', link: repo }],
    search: { provider: 'local' },
  },
})
