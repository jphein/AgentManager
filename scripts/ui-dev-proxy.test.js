'use strict';

// The dev UI (`next dev`) proxies /api/* to the Express server. The server listens on
// PORT (default 8080; see server.ts), so the proxy has to follow PORT too.

const savedEnv = { NODE_ENV: process.env.NODE_ENV, PORT: process.env.PORT };

function restore(name) {
  if (savedEnv[name] === undefined) delete process.env[name];
  else process.env[name] = savedEnv[name];
}

async function devRewrites(port) {
  process.env.NODE_ENV = 'development';
  if (port === undefined) delete process.env.PORT;
  else process.env.PORT = port;
  vi.resetModules();
  const config = (await import('../ui/next.config.ts')).default;
  return config.rewrites();
}

afterEach(() => {
  restore('NODE_ENV');
  restore('PORT');
});

describe('ui dev /api proxy', () => {
  it('targets the server on PORT when PORT is set', async () => {
    const rewrites = await devRewrites('9091');
    expect(rewrites).toEqual([{ source: '/api/:path*', destination: 'http://localhost:9091/api/:path*' }]);
  });

  it('defaults to 8080, the server default, when PORT is unset', async () => {
    const rewrites = await devRewrites(undefined);
    expect(rewrites).toEqual([{ source: '/api/:path*', destination: 'http://localhost:8080/api/:path*' }]);
  });
});
