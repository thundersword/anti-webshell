<template>
  <div class="site-scan">
    <el-card>
      <template #header>
        <div class="card-header">
          <span>手动扫描</span>
          <div class="header-actions">
            <el-select v-model="statusFilter" placeholder="命中状态" clearable style="width: 140px">
              <el-option label="待处理" value="pending" />
              <el-option label="已隔离" value="quarantined" />
              <el-option label="已忽略" value="dismissed" />
            </el-select>
            <el-button :loading="listing" :disabled="scanRunning || starting" @click="startPublicPhp">
              查找 public PHP
            </el-button>
            <el-button type="primary" :loading="starting" :disabled="scanRunning || listing" @click="startScan">
              开始扫描
            </el-button>
          </div>
        </div>
      </template>

      <p class="hint">查找 public PHP 只进入名为 public 的目录，不会遍历站点其余部分。确认后才会隔离，不会自动搬走。</p>

      <div v-if="currentJob" class="job-status">
        <el-descriptions :column="2" border size="small">
          <el-descriptions-item label="任务">#{{ currentJob.id }}</el-descriptions-item>
          <el-descriptions-item label="状态">
            <el-tag :type="jobStatusType(currentJob.status)">{{ jobStatusText(currentJob.status) }}</el-tag>
          </el-descriptions-item>
          <el-descriptions-item label="类型">{{ jobKindText(currentJob.kind) }}</el-descriptions-item>
          <el-descriptions-item :label="currentJob.kind === 'public_php' ? 'public 内文件' : '已扫文件'">
            {{ currentJob.files_scanned || 0 }}
          </el-descriptions-item>
          <el-descriptions-item :label="currentJob.kind === 'public_php' ? 'PHP 文件' : '命中数'">
            {{ currentJob.findings_count || 0 }}
          </el-descriptions-item>
          <el-descriptions-item
            v-if="currentJob.error_message"
            :label="currentJob.status === 'failed' ? '错误' : '提示'"
            :span="2"
          >
            {{ currentJob.error_message }}
          </el-descriptions-item>
        </el-descriptions>
      </div>
      <el-empty v-else description="尚未发起扫描" :image-size="72" />

      <div class="table-actions" v-if="findings.length">
        <el-button
          type="danger"
          :disabled="!selectedIds.length"
          :loading="acting"
          @click="batchAction('quarantine')"
        >
          确认隔离
        </el-button>
        <el-button
          :disabled="!selectedIds.length"
          :loading="acting"
          @click="batchAction('dismiss')"
        >
          忽略
        </el-button>
        <span class="selected-hint" v-if="selectedIds.length">已选 {{ selectedIds.length }} 项</span>
      </div>

      <el-table
        :data="findings"
        v-loading="loading"
        style="width: 100%; margin-top: 12px"
        @selection-change="onSelectionChange"
      >
        <el-table-column type="selection" width="48" :selectable="rowSelectable" />
        <el-table-column prop="file_path" label="文件路径" min-width="260" show-overflow-tooltip />
        <el-table-column prop="rule_id" label="规则" width="180" show-overflow-tooltip />
        <el-table-column prop="severity" label="级别" width="100">
          <template #default="{ row }">
            <el-tag :type="row.severity === 'CRITICAL' ? 'danger' : 'warning'">
              {{ severityText(row.severity) }}
            </el-tag>
          </template>
        </el-table-column>
        <el-table-column prop="detail" label="说明" min-width="160" show-overflow-tooltip />
        <el-table-column prop="status" label="状态" width="100">
          <template #default="{ row }">
            <el-tag :type="findingStatusType(row.status)">{{ findingStatusText(row.status) }}</el-tag>
          </template>
        </el-table-column>
        <el-table-column prop="incident_id" label="Incident" width="160" show-overflow-tooltip />
        <el-table-column label="操作" width="160" fixed="right">
          <template #default="{ row }">
            <template v-if="row.status === 'pending'">
              <el-button link type="danger" size="small" @click="singleAction(row, 'quarantine')">隔离</el-button>
              <el-button link size="small" @click="singleAction(row, 'dismiss')">忽略</el-button>
            </template>
          </template>
        </el-table-column>
      </el-table>
    </el-card>
  </div>
</template>

<script>
import { computed, onMounted, onUnmounted, ref, watch } from 'vue'
import { ElMessage, ElMessageBox } from 'element-plus'
import api from '../api/index.js'

export default {
  name: 'SiteScan',
  setup() {
    const currentJob = ref(null)
    const findings = ref([])
    const loading = ref(false)
    const starting = ref(false)
    const listing = ref(false)
    const acting = ref(false)
    const statusFilter = ref('pending')
    const selectedIds = ref([])
    let pollTimer = null

    const scanRunning = computed(() => {
      const s = currentJob.value?.status
      return s === 'pending' || s === 'running'
    })

    const jobStatusText = (status) =>
      ({ pending: '排队中', running: '扫描中', done: '已完成', failed: '失败' }[status] || status)

    const jobKindText = (kind) => (kind === 'public_php' ? 'public PHP' : '特征扫描')

    const severityText = (severity) => (severity === 'REVIEW' ? '待确认' : severity)

    const jobStatusType = (status) =>
      ({ pending: 'info', running: 'warning', done: 'success', failed: 'danger' }[status] || 'info')

    const findingStatusText = (status) =>
      ({ pending: '待处理', quarantined: '已隔离', dismissed: '已忽略' }[status] || status)

    const findingStatusType = (status) =>
      ({ pending: 'warning', quarantined: 'success', dismissed: 'info' }[status] || 'info')

    const rowSelectable = (row) => row.status === 'pending'

    const stopPoll = () => {
      if (pollTimer) {
        clearInterval(pollTimer)
        pollTimer = null
      }
    }

    const loadJobDetail = async (jobId) => {
      if (!jobId) return
      loading.value = true
      try {
        const params = {}
        if (statusFilter.value) {
          params.finding_status = statusFilter.value
        }
        const data = await api.get(`/scans/${jobId}`, {
          params,
          timeout: 30000,
          skipErrorToast: true
        })
        currentJob.value = data
        findings.value = data.findings || []
        if (data.status === 'pending' || data.status === 'running') {
          startPoll(jobId)
        } else {
          stopPoll()
        }
      } catch (err) {
        ElMessage.error(err?.response?.data?.error || '加载扫描结果失败')
      } finally {
        loading.value = false
      }
    }

    const startPoll = (jobId) => {
      stopPoll()
      pollTimer = setInterval(() => {
        loadJobDetail(jobId)
      }, 3000)
    }

    const loadLatest = async () => {
      try {
        const list = await api.get('/scans', { params: { limit: 1 }, skipErrorToast: true })
        if (Array.isArray(list) && list.length) {
          await loadJobDetail(list[0].id)
        }
      } catch {
        /* empty */
      }
    }

    const beginJob = async (payload, pendingMessage) => {
      const job = await api.post('/scans', payload, { timeout: 30000 })
      currentJob.value = job
      findings.value = []
      ElMessage.success(pendingMessage)
      startPoll(job.id)
      await loadJobDetail(job.id)
    }

    const onStartError = async (err) => {
      if (err?.response?.status === 409 && err.response.data?.job) {
        currentJob.value = err.response.data.job
        await loadJobDetail(err.response.data.job.id)
      }
    }

    const startScan = async () => {
      starting.value = true
      try {
        await beginJob({}, '已开始扫描')
      } catch (err) {
        await onStartError(err)
      } finally {
        starting.value = false
      }
    }

    const startPublicPhp = async () => {
      listing.value = true
      try {
        await beginJob({ kind: 'public_php' }, '已开始查找 public 下的 PHP')
      } catch (err) {
        await onStartError(err)
      } finally {
        listing.value = false
      }
    }

    const onSelectionChange = (rows) => {
      selectedIds.value = rows.map((r) => r.id)
    }

    const refreshAfterAction = async () => {
      if (currentJob.value?.id) {
        await loadJobDetail(currentJob.value.id)
      }
    }

    const batchAction = async (action) => {
      if (!selectedIds.value.length) return
      const label = action === 'quarantine' ? '隔离' : '忽略'
      try {
        await ElMessageBox.confirm(
          `确认对选中的 ${selectedIds.value.length} 个文件执行「${label}」？`,
          '提示',
          { type: 'warning' }
        )
      } catch {
        return
      }
      acting.value = true
      try {
        const result = await api.post(
          '/scans/findings/batch',
          { action, ids: selectedIds.value },
          { timeout: 120000 }
        )
        const okCount = (result.ok || []).length
        const errCount = (result.errors || []).length
        if (okCount) {
          ElMessage.success(`已${label} ${okCount} 项`)
        }
        if (errCount) {
          ElMessage.warning(`${errCount} 项失败`)
        }
        selectedIds.value = []
        await refreshAfterAction()
      } finally {
        acting.value = false
      }
    }

    const singleAction = async (row, action) => {
      const label = action === 'quarantine' ? '隔离' : '忽略'
      try {
        await ElMessageBox.confirm(`确认${label}该文件？\n${row.file_path}`, '提示', {
          type: 'warning'
        })
      } catch {
        return
      }
      acting.value = true
      try {
        const path =
          action === 'quarantine'
            ? `/scans/findings/${row.id}/quarantine`
            : `/scans/findings/${row.id}/dismiss`
        await api.post(path, {}, { timeout: 120000 })
        ElMessage.success(`已${label}`)
        await refreshAfterAction()
      } finally {
        acting.value = false
      }
    }

    watch(statusFilter, () => {
      if (currentJob.value?.id) {
        loadJobDetail(currentJob.value.id)
      }
    })

    onMounted(() => {
      loadLatest()
    })

    onUnmounted(() => {
      stopPoll()
    })

    return {
      currentJob,
      findings,
      loading,
      starting,
      listing,
      acting,
      statusFilter,
      selectedIds,
      scanRunning,
      jobStatusText,
      jobKindText,
      severityText,
      jobStatusType,
      findingStatusText,
      findingStatusType,
      rowSelectable,
      startScan,
      startPublicPhp,
      onSelectionChange,
      batchAction,
      singleAction
    }
  }
}
</script>

<style scoped>
.card-header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
}
.header-actions {
  display: flex;
  align-items: center;
  gap: 8px;
  flex-wrap: wrap;
}
.hint {
  margin: 0 0 12px;
  color: #909399;
  font-size: 13px;
}
.job-status {
  margin-bottom: 12px;
}
.table-actions {
  display: flex;
  align-items: center;
  gap: 8px;
  margin-top: 16px;
}
.selected-hint {
  color: #909399;
  font-size: 13px;
}
</style>
