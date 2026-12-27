import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import App from './App';
import './index.css';
const root = document.getElementById('root')!;
if (root.dataset.surface === 'site') {
  document.querySelectorAll<HTMLElement>('.try, .web-note').forEach(element => { element.hidden = false; });
}
createRoot(root).render(<StrictMode><App landing={root.dataset.surface === 'site'} /></StrictMode>);
