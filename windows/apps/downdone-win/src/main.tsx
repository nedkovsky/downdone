import React from 'react';
import { createRoot } from 'react-dom/client';
import App from './App';
import { TrayPhoneView } from './views/TrayPhoneView';
import './styles/bento.css';
const Root = new URLSearchParams(window.location.search).has('tray-phone') ? TrayPhoneView : App;
createRoot(document.getElementById('root')!).render(<React.StrictMode><Root /></React.StrictMode>);
