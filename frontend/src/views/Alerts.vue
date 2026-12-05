<template>
  <div class="alerts">
    <el-card>
      <template #header>
        <span>告警配置</span>
      </template>

      <el-alert
        type="info"
        :closable="false"
        title="全局告警：对所有站点与控制面生效"
        style="margin-bottom: 12px"
      />

      <el-table :data="alertConfigs" style="width: 100%">
        <el-table-column prop="type" label="告警类型">
          <template #default="{ row }">
            <el-tag>{{ getAlertTypeName(row.type) }}</el-tag>
          </template>
        </el-table-column>
        <el-table-column prop="enabled" label="启用状态">
          <template #default="{ row }">
            <el-switch v-model="row.enabled" />
          </template>
        </el-table-column>
        <el-table-column label="Webhook / 邮箱">
          <template #default="{ row }">
            <el-input
              v-if="row.type === 'email'"
              v-model="row.alert_email"
              placeholder="alert@example.com"
            />
            <el-input
              v-else
              v-model="row.webhook_url"
              placeholder="https://..."
            />
          </template>
        </el-table-column>
      </el-table>
      <el-form inline style="margin-top: 16px">
        <el-form-item label="安静时段">
          <el-input v-model="quietStart" style="width: 100px" placeholder="23:00" />
          <span style="margin: 0 8px">至</span>
          <el-input v-model="quietEnd" style="width: 100px" placeholder="07:00" />
        </el-form-item>
      </el-form>
      <p style="margin: 0 0 12px; color: var(--el-text-color-secondary)">
        此时间内白名单伪装文件只隔离不推送，结束后合并成一条。按服务器本地时间。跨过午夜时开始写在结束前面，例如 23:00 至 07:00。
      </p>
      <el-button
        type="primary"
        :loading="alertSaving"
        style="margin-top: 12px"
        @click="saveAlerts"
      >
        保存告警配置
      </el-button>
    </el-card>
  </div>
</template>

<script>
import { ref, onMounted } from 'vue'
import api from '../api/index.js'
import { ElMessage } from 'element-plus'

export default {
  name: 'Alerts',
  setup() {
    const alertConfigs = ref([])
    const alertSaving = ref(false)
    const quietStart = ref('23:00')
    const quietEnd = ref('07:00')

    const loadAlertConfigs = async () => {
      try {
        const data = await api.get('/config/alert-config')
        alertConfigs.value = data
        const policy = await api.get('/config/alert-policy')
        quietStart.value = policy.quiet_start || '23:00'
        quietEnd.value = policy.quiet_end || '07:00'
      } catch (error) {
        ElMessage.error('加载告警配置失败')
      }
    }

    const saveAlerts = async () => {
      alertSaving.value = true
      try {
        const data = await api.put('/config/alert-config', {
          channels: alertConfigs.value.map((row) => ({
            id: row.id,
            enabled: row.enabled,
            webhook_url: row.webhook_url,
            alert_email: row.alert_email
          })),
          quiet_start: quietStart.value,
          quiet_end: quietEnd.value
        })
        alertConfigs.value = data.channels || []
        if (data.quiet_start) quietStart.value = data.quiet_start
        if (data.quiet_end) quietEnd.value = data.quiet_end
        ElMessage.success('告警配置已保存')
      } catch (error) {
        ElMessage.error('保存告警配置失败')
      } finally {
        alertSaving.value = false
      }
    }

    const getAlertTypeName = (type) => {
      const map = {
        email: '邮件',
        wechat: '企业微信',
        dingtalk: '钉钉'
      }
      return map[type] || type
    }

    onMounted(() => {
      loadAlertConfigs()
    })

    return {
      alertConfigs,
      alertSaving,
      quietStart,
      quietEnd,
      saveAlerts,
      getAlertTypeName
    }
  }
}
</script>