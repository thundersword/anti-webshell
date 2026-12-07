<template>
  <div class="site-workspace">
    <el-page-header @back="$router.push('/sites')" :content="pageTitle" />
    <el-tabs :model-value="activeTab" @tab-change="onTab">
      <el-tab-pane label="概览" name="overview" />
      <el-tab-pane label="配置" name="config" />
      <el-tab-pane label="监控" name="monitor" />
      <el-tab-pane label="事件" name="events" />
      <el-tab-pane label="扫描" name="scan" />
    </el-tabs>
    <router-view :key="siteId" />
  </div>
</template>

<script>
import { computed, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { useSiteStore } from '../store/site.js'
import api from '../api/index.js'

export default {
  name: 'SiteWorkspace',
  props: {
    siteId: {
      type: String,
      required: true
    }
  },
  setup(props) {
    const route = useRoute()
    const router = useRouter()
    const siteStore = useSiteStore()

    const pageTitle = computed(() => {
      const site = siteStore.sites.find((s) => s.site_id === props.siteId)
      return site?.name ? `站点 ${site.name}` : `站点 ${props.siteId}`
    })

    const activeTab = computed(() => {
      const name = route.name
      if (name === 'SiteConfig') return 'config'
      if (name === 'SiteMonitor') return 'monitor'
      if (name === 'SiteEvents') return 'events'
      if (name === 'SiteScan') return 'scan'
      return 'overview'
    })

    const tabRoutes = {
      overview: () => `/sites/${props.siteId}`,
      config: () => `/sites/${props.siteId}/config`,
      monitor: () => `/sites/${props.siteId}/monitor`,
      events: () => `/sites/${props.siteId}/events`,
      scan: () => `/sites/${props.siteId}/scan`
    }

    const onTab = (tab) => {
      const to = tabRoutes[tab]?.() ?? tabRoutes.overview()
      if (route.path !== to) {
        router.push(to)
      }
    }

    const verifySite = async () => {
      try {
        const data = await api.get('/sites')
        siteStore.setSites(data)
        const exists = data.some((s) => s.site_id === props.siteId)
        if (!exists) {
          router.replace('/sites')
          return
        }
        siteStore.setCurrentSiteId(props.siteId)
      } catch {
        router.replace('/sites')
      }
    }

    watch(
      () => props.siteId,
      (id) => {
        if (id) {
          verifySite()
        }
      },
      { immediate: true }
    )

    return {
      pageTitle,
      activeTab,
      onTab
    }
  }
}
</script>

<style scoped>
.site-workspace {
  min-height: 200px;
}
</style>