const mockPlatform = { OS: 'android', Version: 29 };
const mockCheck = jest.fn(async () => 'denied');
const mockRequest = jest.fn(async () => 'granted');
const mockIsAllFilesAccessGranted = jest.fn(async () => true);
jest.mock('react-native', () => ({ Platform: mockPlatform }));
jest.mock('react-native-permissions', () => ({
    check: mockCheck,
    request: mockRequest,
    PERMISSIONS: {
        ANDROID: {
            READ_EXTERNAL_STORAGE: 'read',
            WRITE_EXTERNAL_STORAGE: 'write',
        },
    },
    RESULTS: { GRANTED: 'granted', BLOCKED: 'blocked' },
}));
jest.mock('@/infra/systemGates', () => ({
    __esModule: true,
    default: { isAllFilesAccessGranted: mockIsAllFilesAccessGranted },
}));

function loadPermission(os: string, version: number) {
    mockPlatform.OS = os;
    mockPlatform.Version = version;
    let permission!: typeof import('./permission');
    jest.isolateModules(() => {
        permission = jest.requireActual('./permission');
    });
    return permission;
}

beforeEach(() => jest.clearAllMocks());

it('iOS 在调用时判断平台，读写应用目录免申请权限', async () => {
    const permission = loadPermission('android', 29);
    mockPlatform.OS = 'ios';
    await expect(permission.checkStorageReadAccess()).resolves.toBe('granted');
    await expect(permission.requestStorageReadAccess()).resolves.toBe(
        'granted',
    );
    await expect(permission.requestStorageWriteAccess()).resolves.toBe(
        'granted',
    );
    expect(mockCheck).not.toHaveBeenCalled();
    expect(mockRequest).not.toHaveBeenCalled();
    expect(mockIsAllFilesAccessGranted).not.toHaveBeenCalled();
});

it('Android 10 保留独立的读写权限检查和请求', async () => {
    const permission = loadPermission('android', 29);
    await expect(permission.checkStorageReadAccess()).resolves.toBe('denied');
    await expect(permission.requestStorageReadAccess()).resolves.toBe(
        'granted',
    );
    await expect(permission.requestStorageWriteAccess()).resolves.toBe(
        'granted',
    );
    expect(mockCheck).toHaveBeenCalledWith('read');
    expect(mockRequest.mock.calls).toEqual([['read'], ['write']]);
});

it('Android 11 继续走全文件访问', async () => {
    const permission = loadPermission('android', 30);
    await expect(permission.checkStorageReadAccess()).resolves.toBe('granted');
    await expect(permission.requestStorageReadAccess()).resolves.toBe(
        'granted',
    );
    await expect(permission.requestStorageWriteAccess()).resolves.toBe(
        'granted',
    );
    expect(mockIsAllFilesAccessGranted).toHaveBeenCalledTimes(3);
    expect(mockRequest).not.toHaveBeenCalled();
});

it('其他平台仍返回 denied', async () => {
    const permission = loadPermission('web', 0);
    await expect(permission.checkStorageReadAccess()).resolves.toBe('denied');
    await expect(permission.requestStorageReadAccess()).resolves.toBe('denied');
    await expect(permission.requestStorageWriteAccess()).resolves.toBe(
        'denied',
    );
});
