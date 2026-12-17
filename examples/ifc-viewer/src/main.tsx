import { profileEditRender } from './lib/edit-render-profile'
import { Profiler, StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import App from './App'
import './styles.css'

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    {import.meta.env.DEV ? <Profiler id="viewer" onRender={(_id, phase, duration) => profileEditRender(`react.${phase}`, duration)}><App /></Profiler> : <App />}
  </StrictMode>,
)
