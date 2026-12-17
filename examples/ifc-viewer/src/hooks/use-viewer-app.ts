import { useCallback, useEffect, useRef, useState } from 'react'
import type { ChangeEvent, DragEvent } from 'react'
import { useShallow } from 'zustand/react/shallow'
import { useViewerStore } from '../stores/viewer-store'
import { dropModeAt, isGeometryImportFile, isIfcFile } from '../lib/file-open'
import { openImport } from '../stores/import-preview-store'
import { PHONE_MAX } from '../stores/ui-store'
import { modalDialogOpen } from '../lib/modal'
import { viewerStore } from '../stores/viewer-store'
import type { IfcOpenMode } from '../types'

/**
 * While a modal dialog is open (an edit's scope preview, Export, a confirmation) the page under it
 * takes no files: no drop overlay, and the cursor says no. Its events reach App through the
 * dialog's portal, so the check is here rather than on the canvas.
 */
function refuseDrop(event: DragEvent<HTMLElement>) {
  if (!modalDialogOpen()) return false
  event.dataTransfer.dropEffect = 'none'
  return true
}

export function useViewerApp() {
  const { models, openFiles, openSample, disposeSession } = useViewerStore(useShallow((state) => ({
    models: state.models,
    openFiles: state.openFiles,
    openSample: state.openSample,
    disposeSession: state.disposeSession,
  })))
  const [dragState, setDragState] = useState<{
    active: boolean
    mode: IfcOpenMode
    fileCount: number
  }>({ active: false, mode: 'replace', fileCount: 0 })
  const inputRef = useRef<HTMLInputElement>(null)
  const pickerMode = useRef<IfcOpenMode>('replace')

  useEffect(() => {
    void openSample()
  }, [openSample])

  useEffect(() => () => disposeSession(), [disposeSession])

  useEffect(() => {
    const clearDrag = () => setDragState((state) => (
      state.active ? { ...state, active: false, fileCount: 0 } : state
    ))
    document.addEventListener('dragend', clearDrag)
    window.addEventListener('blur', clearDrag)
    return () => {
      document.removeEventListener('dragend', clearDrag)
      window.removeEventListener('blur', clearDrag)
    }
  }, [])

  const openFilePicker = useCallback((mode: IfcOpenMode = 'replace') => {
    pickerMode.current = mode
    if (inputRef.current) {
      inputRef.current.value = ''
      inputRef.current.click()
    }
  }, [])
  const handleFileChange = useCallback((event: ChangeEvent<HTMLInputElement>) => {
    const files = [...(event.target.files ?? [])]
    if (files.length > 0) void openFiles(files, pickerMode.current)
    event.target.value = ''
  }, [openFiles])
  const handleDragEnter = useCallback((event: DragEvent<HTMLElement>) => {
    if (!event.dataTransfer.types.includes('Files')) return
    event.preventDefault()
    if (refuseDrop(event)) return
    const bounds = event.currentTarget.getBoundingClientRect()
    setDragState({
      active: true,
      mode: dropModeAt(event.clientX, event.clientY, bounds, models.length > 0, window.innerWidth <= PHONE_MAX),
      fileCount: event.dataTransfer.items.length,
    })
  }, [models.length])
  const handleDragOver = useCallback((event: DragEvent<HTMLElement>) => {
    if (!event.dataTransfer.types.includes('Files')) return
    event.preventDefault()
    if (refuseDrop(event)) return
    event.dataTransfer.dropEffect = 'copy'
    const bounds = event.currentTarget.getBoundingClientRect()
    const mode = dropModeAt(
      event.clientX,
      event.clientY,
      bounds,
      models.length > 0,
      window.innerWidth <= PHONE_MAX,
    )
    setDragState((state) => ({
      active: true,
      mode,
      fileCount: event.dataTransfer.items.length || state.fileCount,
    }))
  }, [models.length])
  const handleDragLeave = useCallback((event: DragEvent<HTMLElement>) => {
    const next = event.relatedTarget
    if (next instanceof Node && event.currentTarget.contains(next)) return
    setDragState((state) => ({ ...state, active: false, fileCount: 0 }))
  }, [])
  const handleDrop = useCallback((event: DragEvent<HTMLElement>) => {
    event.preventDefault()
    setDragState((state) => ({ ...state, active: false, fileCount: 0 }))
    if (modalDialogOpen()) return
    const files = [...event.dataTransfer.files]
    if (files.length === 0) return
    const id = viewerStore.getState().activeModelId
    if (id && !files.some(isIfcFile) && files.some(isGeometryImportFile)) {
      void openImport(id, false, files)
      return
    }
    const bounds = event.currentTarget.getBoundingClientRect()
    const mode = dropModeAt(
      event.clientX,
      event.clientY,
      bounds,
      models.length > 0,
      window.innerWidth <= PHONE_MAX,
    )
    void openFiles(files, mode)
  }, [models.length, openFiles])

  return {
    dragState,
    hasModels: models.length > 0,
    inputRef,
    openFilePicker,
    handleFileChange,
    handleDragEnter,
    handleDragOver,
    handleDragLeave,
    handleDrop,
  }
}
