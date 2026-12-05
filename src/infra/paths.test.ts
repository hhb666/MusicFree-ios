const documents = '/sandbox/Documents';
const library = '/sandbox/Library';
const external = '/android/files';

let mockOS: 'ios' | 'android';
let mockLibraryPath: string | undefined;

jest.mock('@/infra/device', () => ({ os: mockOS }));
jest.mock('@dr.pogodin/react-native-fs', () => ({
    DocumentDirectoryPath: documents,
    ExternalDirectoryPath: external,
    LibraryDirectoryPath: mockLibraryPath,
}));

it.each([
    [
        'iOS Library',
        'ios',
        library,
        documents,
        `${library}/Application Support/MusicFree`,
    ],
    [
        'iOS 空 Library',
        'ios',
        '',
        documents,
        `${documents}/Application Support/MusicFree`,
    ],
    [
        'iOS 缺少 Library',
        'ios',
        undefined,
        documents,
        `${documents}/Application Support/MusicFree`,
    ],
    ['Android', 'android', library, external, external],
] as const)('%s 的存储路径', (_, os, libraryPath, userRoot, internalRoot) => {
    mockOS = os;
    mockLibraryPath = libraryPath;

    jest.isolateModules(() => {
        const paths = jest.requireActual<typeof import('./paths')>('./paths');
        expect(paths.userDocumentsPath).toBe(userRoot);
        expect(paths.basePath).toBe(internalRoot);
        expect(paths.defaultDownloadDir).toBe(`${userRoot}/download`);
        expect(paths.lyricDir).toBe(`${internalRoot}/lyric`);
    });
});
