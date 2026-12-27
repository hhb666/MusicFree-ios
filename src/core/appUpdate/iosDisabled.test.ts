/**
 * iOS 更新提醒关闭单测：即使上游清单有更高版本，iOS 也不请求清单、不写检查时间、不推送更新
 */
import axios from 'axios';

import { AppUpdate, isAppUpdateSupported } from '.';

const mockGetObject = jest.fn();
const mockSetObject = jest.fn();

jest.mock('@/infra/storage', () => ({
    getOrCreateMMKV: jest.fn(() => ({})),
    getObject: (...args: unknown[]) => mockGetObject(...args),
    setObject: (...args: unknown[]) => mockSetObject(...args),
}));

jest.mock('axios', () => ({
    __esModule: true,
    default: { get: jest.fn() },
}));

jest.mock('@/infra/device', () => ({ appVersion: '1.0.2', os: 'ios' }));

const mockedGet = axios.get as jest.MockedFunction<typeof axios.get>;

beforeEach(() => {
    mockedGet.mockReset();
    mockGetObject.mockReset();
    mockSetObject.mockReset();
    mockedGet.mockResolvedValue({
        data: {
            version: '9.9.9',
            changeLog: ['新版发布'],
            download: ['https://example.com/app.apk'],
        },
    });
});

describe('AppUpdate on iOS', () => {
    it('标记不支持应用更新检查', () => {
        expect(isAppUpdateSupported).toBe(false);
    });

    it('checkIfDue 直接返回 undefined，不访问网络也不写存储', async () => {
        await expect(new AppUpdate().checkIfDue()).resolves.toBeUndefined();
        expect(mockedGet).not.toHaveBeenCalled();
        expect(mockGetObject).not.toHaveBeenCalled();
        expect(mockSetObject).not.toHaveBeenCalled();
    });

    it('check 直接返回 upToDate，不访问网络也不写存储', async () => {
        await expect(new AppUpdate().check()).resolves.toEqual({
            kind: 'upToDate',
        });
        expect(mockedGet).not.toHaveBeenCalled();
        expect(mockSetObject).not.toHaveBeenCalled();
    });
});
