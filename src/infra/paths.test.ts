const EXTERNAL = '/storage/emulated/0/Android/data/app/files';
const DOCUMENT = '/sandbox/Documents';
const LIBRARY = '/sandbox/Library';

function loadPaths(options: {
    os?: 'ios' | 'android';
    external?: string | null;
    library?: string;
    setFails?: boolean;
}) {
    const set = jest.fn(() => {
        if (options.setFails) {
            throw new Error('MMKV 写入失败');
        }
    });
    const createMMKV = jest.fn(() => ({ set }));
    let paths!: typeof import('./paths');
    jest.isolateModules(() => {
        jest.doMock('@dr.pogodin/react-native-fs', () => ({
            DocumentDirectoryPath: DOCUMENT,
            ExternalDirectoryPath: options.external,
            LibraryDirectoryPath: options.library,
        }));
        jest.doMock('react-native-mmkv', () => ({ createMMKV }));
        jest.doMock('@/infra/device', () => ({ os: options.os ?? 'android' }));
        paths = jest.requireActual('./paths');
    });
    return { paths, createMMKV, set };
}

describe('Android 存储路径', () => {
    it.each([
        ['外部私有目录可写', EXTERNAL, false, EXTERNAL],
        ['外部私有目录不可写', EXTERNAL, true, DOCUMENT],
        ['外部私有目录为 null', null, false, DOCUMENT],
        ['外部私有目录为空串', '', false, DOCUMENT],
    ] as const)('%s', (_, external, setFails, root) => {
        const { paths, createMMKV, set } = loadPaths({ external, setFails });

        expect(paths.basePath).toBe(root);
        expect(paths.userDocumentsPath).toBe(root);
        expect(paths.defaultDownloadDir).toBe(`${root}/download`);
        expect(paths.lyricDir).toBe(`${root}/lyric`);
        if (external) {
            expect(createMMKV).toHaveBeenCalledWith({
                id: 'App.storageProbe',
                path: `${EXTERNAL}/mmkv`,
            });
            expect(set).toHaveBeenCalledWith('ok', true);
        } else {
            expect(createMMKV).not.toHaveBeenCalled();
        }
    });
});

describe('iOS 存储路径', () => {
    it.each([
        ['Library 可用', LIBRARY, LIBRARY],
        ['Library 为空串', '', DOCUMENT],
        ['Library 缺失', undefined, DOCUMENT],
    ] as const)('%s', (_, library, internalRoot) => {
        const { paths, createMMKV } = loadPaths({
            os: 'ios',
            external: EXTERNAL,
            library,
        });
        const basePath = `${internalRoot}/Application Support/MusicFree`;

        expect(paths.basePath).toBe(basePath);
        expect(paths.userDocumentsPath).toBe(DOCUMENT);
        expect(paths.defaultDownloadDir).toBe(`${DOCUMENT}/download`);
        expect(paths.lyricDir).toBe(`${basePath}/lyric`);
        expect(createMMKV).not.toHaveBeenCalled();
    });
});
