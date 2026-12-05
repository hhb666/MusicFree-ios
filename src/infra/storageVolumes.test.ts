let mockOS: 'ios' | 'android';
jest.mock('@/infra/device', () => ({ os: mockOS }));
jest.mock('@/infra/paths', () => ({
    userDocumentsPath: '/sandbox/Documents/',
}));
const mockGetStorageVolumes = jest.fn(async () => [
    { path: '/storage/emulated/0/', isMounted: true },
]);
jest.mock('@/infra/systemGates', () => ({
    __esModule: true,
    default: { getStorageVolumes: mockGetStorageVolumes },
}));

function loadVolumes(os: typeof mockOS) {
    mockOS = os;
    let volumes!: typeof import('./storageVolumes');
    jest.isolateModules(() => {
        volumes = jest.requireActual('./storageVolumes');
    });
    return volumes;
}

it('iOS 使用去掉尾斜杠的 Documents，不枚举外部存储卷', async () => {
    const volumes = loadVolumes('ios');
    expect(volumes.PRIMARY_STORAGE_ROOT).toBe('/sandbox/Documents');
    await expect(volumes.getMountedVolumes()).resolves.toEqual([]);
    expect(mockGetStorageVolumes).not.toHaveBeenCalled();
});

it('Android 保留原主存储根与卷枚举', async () => {
    const volumes = loadVolumes('android');
    expect(volumes.PRIMARY_STORAGE_ROOT).toBe('/storage/emulated/0');
    await expect(volumes.getMountedVolumes()).resolves.toEqual([
        { path: '/storage/emulated/0', isMounted: true },
    ]);
});

export {};
