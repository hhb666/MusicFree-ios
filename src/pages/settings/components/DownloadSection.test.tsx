import { Platform } from 'react-native';
import { act, create, type ReactTestRenderer } from 'react-test-renderer';

import { DownloadSection } from './DownloadSection';

jest.mock('@/components/ui/Section', () => ({ Section: 'Section' }));
jest.mock('@/core/download', () => ({ isDownloadSupported: true }));
jest.mock('@/core/localMusic', () => ({
    useAddDownloadsToLibrary: () => false,
    localMusic: { setScanSettings: jest.fn() },
}));
jest.mock('@/i18n', () => ({ useT: () => (key: string) => key }));
jest.mock('../hooks/useDownloadDirSetting', () => ({
    useDownloadDirSetting: () => ({
        dir: '/downloads',
        isDefault: false,
        choosing: false,
        resetting: false,
    }),
}));
jest.mock('./SettingRows', () => ({
    ActionRow: 'ActionRow',
    ChoiceRow: 'ChoiceRow',
    ControlledSwitchRow: 'ControlledSwitchRow',
    SwitchRow: 'SwitchRow',
}));

let renderer: ReactTestRenderer;

afterEach(() => {
    act(() => renderer.unmount());
    jest.restoreAllMocks();
});

it.each([
    ['ios', []],
    ['android', ['settings.download.dir', 'settings.download.dirReset']],
] as const)('%s 显示适用的下载设置', (os, directoryLabels) => {
    jest.replaceProperty(Platform, 'OS', os);
    act(() => {
        renderer = create(<DownloadSection />);
    });

    const actions = renderer.root.findAllByType('ActionRow' as never);
    expect(actions.map(row => row.props.label)).toEqual(directoryLabels);
    for (const label of [
        'settings.download.useCellularNetwork',
        'settings.download.addToLibrary',
        'settings.download.quality',
        'settings.qualityFallback',
        'settings.download.maxConcurrent',
        'settings.download.interval',
    ]) {
        expect(renderer.root.findAllByProps({ label })).toHaveLength(1);
    }
});
