import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

// O site publicado na raiz usa caminhos absolutos para assets.
export default defineConfig({
  plugins: [react()],
  base: '/',
});
